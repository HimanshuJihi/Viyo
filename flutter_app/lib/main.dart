import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image/image.dart' as img;
import 'package:file_picker/file_picker.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:youtube_player_flutter/youtube_player_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'firebase_options.dart';

Uri _viyouContentUri(String view, String id) =>
    Uri.https('viyou.in', '/', {'view': view, 'id': id});

const _mediaMimeTypesByExtension = <String, String>{
  'mp4': 'video/mp4',
  'm4v': 'video/x-m4v',
  'mov': 'video/quicktime',
  'webm': 'video/webm',
  'mkv': 'video/x-matroska',
  'avi': 'video/x-msvideo',
  'wmv': 'video/x-ms-wmv',
  'asf': 'video/x-ms-asf',
  '3gp': 'video/3gpp',
  '3g2': 'video/3gpp2',
  'mpeg': 'video/mpeg',
  'mpg': 'video/mpeg',
  'ogv': 'video/ogg',
  'flv': 'video/x-flv',
  'ts': 'video/mp2t',
  'm2ts': 'video/mp2t',
  'mts': 'video/mp2t',
  'vob': 'video/dvd',
  'm3u8': 'application/vnd.apple.mpegurl',
  'mp3': 'audio/mpeg',
  'm4a': 'audio/mp4',
  'aac': 'audio/aac',
  'wav': 'audio/wav',
  'ogg': 'audio/ogg',
  'flac': 'audio/flac',
};

String videoContentTypeForName(String name, {String? mimeType}) {
  final suppliedMimeType = mimeType?.toLowerCase();
  if (suppliedMimeType != null &&
      (suppliedMimeType.startsWith('video/') ||
          suppliedMimeType == 'application/vnd.apple.mpegurl')) {
    return suppliedMimeType;
  }
  final extension = name.split('.').last.toLowerCase();
  return _mediaMimeTypesByExtension[extension] ??
      suppliedMimeType ??
      'application/octet-stream';
}

String _videoExtensionForMime(String mimeType) {
  for (final entry in _mediaMimeTypesByExtension.entries) {
    if (entry.value == mimeType.toLowerCase()) return entry.key;
  }
  return 'bin';
}

bool hasPlayableMediaSource(String? source) {
  final value = source?.trim() ?? '';
  if (value.isEmpty) return false;
  final normalized = value.toLowerCase();
  return normalized.startsWith('http://') ||
      normalized.startsWith('https://') ||
      normalized.startsWith('data:video/') ||
      normalized.startsWith('data:audio/') ||
      normalized.startsWith('data:application/octet-stream;') &&
          normalized.contains('video');
}

bool _flicksGlobalMuted = true;

Future<VideoPlayerController> _buildVideoController(String rawUrl) async {
  final value = rawUrl.trim();
  if (kIsWeb) {
    return VideoPlayerController.networkUrl(Uri.parse(value));
  }
  if (value.startsWith('data:video/') || value.startsWith('data:audio/')) {
    final data = UriData.fromUri(Uri.parse(value));
    if (data.mimeType.startsWith('video/') ||
        data.mimeType.startsWith('audio/')) {
      final bytes = data.contentAsBytes();
      final extension = _videoExtensionForMime(data.mimeType);
      final file = File(
        '${(await getTemporaryDirectory()).path}/viyou_video_${DateTime.now().millisecondsSinceEpoch}.$extension',
      );
      await file.writeAsBytes(bytes);
      return VideoPlayerController.file(file);
    }
  }
  return VideoPlayerController.networkUrl(Uri.parse(value));
}

Future<File> _downloadVideoToTemporaryFile(String source) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  try {
    final request = await client.getUrl(Uri.parse(source));
    request.headers.set(HttpHeaders.acceptHeader, 'video/*,audio/*,*/*;q=0.8');
    final response = await request.close();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw HttpException('Video server returned HTTP ${response.statusCode}');
    }

    final contentType = response.headers.contentType?.mimeType.toLowerCase();
    if (contentType != null &&
        (contentType.startsWith('text/') ||
            contentType == 'application/json')) {
      await response.drain<void>();
      throw FormatException('Video server returned $contentType');
    }

    var extension = contentType == null
        ? 'bin'
        : _videoExtensionForMime(contentType);
    if (extension == 'bin') {
      final pathExtension = Uri.parse(
        source,
      ).pathSegments.last.split('.').last.toLowerCase();
      extension = _mediaMimeTypesByExtension.containsKey(pathExtension)
          ? pathExtension
          : 'mp4';
    }
    final file = File(
      '${(await getTemporaryDirectory()).path}/viyou_stream_${DateTime.now().millisecondsSinceEpoch}.$extension',
    );
    await response.pipe(file.openWrite());
    return file;
  } finally {
    client.close(force: true);
  }
}

Future<VideoPlayerController> _initializeVideoControllerWithFallback(
  String source,
) async {
  final controller = await _buildVideoController(source);
  try {
    await controller.initialize();
    return controller;
  } catch (networkError) {
    await controller.dispose();
    final uri = Uri.tryParse(source);
    if (kIsWeb ||
        uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      rethrow;
    }
    try {
      final file = await _downloadVideoToTemporaryFile(source);
      final fileController = VideoPlayerController.file(file);
      await fileController.initialize();
      return fileController;
    } catch (fileError) {
      throw StateError(
        'Network playback failed: $networkError. Local stream playback failed: $fileError',
      );
    }
  }
}

Future<bool> _requestAppPermission(
  BuildContext context,
  Permission permission, {
  required String title,
  required String explanation,
}) async {
  var status = await permission.status;
  if (status.isGranted || status.isLimited || status.isProvisional) return true;
  if (!context.mounted) return false;

  final mustOpenSettings = status.isPermanentlyDenied || status.isRestricted;
  final proceed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      content: Text(explanation),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(mustOpenSettings ? 'Open settings' : 'Continue'),
        ),
      ],
    ),
  );
  if (proceed != true) return false;
  if (mustOpenSettings) {
    await openAppSettings();
    return false;
  }

  status = await permission.request();
  if (status.isGranted || status.isLimited || status.isProvisional) return true;
  if ((status.isPermanentlyDenied || status.isRestricted) && context.mounted) {
    final openSettings = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Permission is off'),
        content: const Text(
          'You can enable this permission later in the app settings.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Open settings'),
          ),
        ],
      ),
    );
    if (openSettings == true) await openAppSettings();
  }
  return false;
}

Future<XFile?> _pickImageWithCameraChoice(
  BuildContext context, {
  required String purpose,
}) async {
  final source = await showModalBottomSheet<ImageSource>(
    context: context,
    backgroundColor: const Color(0xff151515),
    builder: (sheetContext) => SafeArea(
      child: Wrap(
        children: [
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Choose from gallery'),
            onTap: () => Navigator.pop(sheetContext, ImageSource.gallery),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: const Text('Take a photo'),
            onTap: () => Navigator.pop(sheetContext, ImageSource.camera),
          ),
        ],
      ),
    ),
  );
  if (source == null) return null;
  if (source == ImageSource.camera &&
      !kIsWeb &&
      !await _requestAppPermission(
        context,
        Permission.camera,
        title: 'Allow camera access?',
        explanation: 'Viyou needs camera access to $purpose.',
      )) {
    return null;
  }
  return ImagePicker().pickImage(source: source);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  runApp(const ViyouApp());
}

class _MiniPlayerManager extends ChangeNotifier {
  static final instance = _MiniPlayerManager();

  BlogRecord? video;
  VideoPlayerController? videoController;
  YoutubePlayerController? youtubeController;
  final Set<String> _hiddenReasons = <String>{};
  bool _restoring = false;
  bool _overlaySuppressed = false;
  bool _isPlaying = true;
  bool _resumeAfterHidden = false;
  bool viewCounted = false;
  double playbackRate = 1;
  Offset? _miniPlayerOffset;

  bool get shouldShow =>
      video != null &&
      _hiddenReasons.isEmpty &&
      !_restoring &&
      !_overlaySuppressed;
  bool get isPlaying => _isPlaying;

  Offset miniPlayerPosition({
    required Size viewport,
    required Size playerSize,
    required EdgeInsets safePadding,
  }) {
    final minX = safePadding.left + 8;
    final maxX = (viewport.width - safePadding.right - playerSize.width - 8)
        .clamp(minX, double.infinity)
        .toDouble();
    final minY = safePadding.top + 8;
    final maxY = (viewport.height - safePadding.bottom - playerSize.height - 8)
        .clamp(minY, double.infinity)
        .toDouble();
    final current =
        _miniPlayerOffset ??
        Offset(
          maxX,
          (viewport.height - safePadding.bottom - playerSize.height - 72)
              .clamp(minY, maxY)
              .toDouble(),
        );
    final clamped = Offset(
      current.dx.clamp(minX, maxX).toDouble(),
      current.dy.clamp(minY, maxY).toDouble(),
    );
    _miniPlayerOffset = clamped;
    return clamped;
  }

  void moveMiniPlayer(
    Offset delta, {
    required Size viewport,
    required Size playerSize,
    required EdgeInsets safePadding,
  }) {
    final current = miniPlayerPosition(
      viewport: viewport,
      playerSize: playerSize,
      safePadding: safePadding,
    );
    final minX = safePadding.left + 8;
    final maxX = (viewport.width - safePadding.right - playerSize.width - 8)
        .clamp(minX, double.infinity)
        .toDouble();
    final minY = safePadding.top + 8;
    final maxY = (viewport.height - safePadding.bottom - playerSize.height - 8)
        .clamp(minY, double.infinity)
        .toDouble();
    _miniPlayerOffset = Offset(
      (current.dx + delta.dx).clamp(minX, maxX).toDouble(),
      (current.dy + delta.dy).clamp(minY, maxY).toDouble(),
    );
    notifyListeners();
  }

  void start(
    BlogRecord nextVideo, {
    VideoPlayerController? videoController,
    YoutubePlayerController? youtubeController,
    required bool isPlaying,
    required bool viewCounted,
    required double playbackRate,
  }) {
    video = nextVideo;
    this.videoController = videoController;
    this.youtubeController = youtubeController;
    _restoring = false;
    _overlaySuppressed = false;
    _isPlaying = isPlaying;
    _resumeAfterHidden = false;
    this.viewCounted = viewCounted;
    this.playbackRate = playbackRate;
    videoController?.addListener(_syncPlaybackState);
    notifyListeners();
  }

  ({
    VideoPlayerController? video,
    YoutubePlayerController? youtube,
    bool viewCounted,
    double playbackRate,
    bool isPlaying,
  })?
  take(String videoId) {
    if (video?.id != videoId) return null;
    final controllers = (
      video: videoController,
      youtube: youtubeController,
      viewCounted: viewCounted,
      playbackRate: playbackRate,
      isPlaying: _isPlaying,
    );
    videoController?.removeListener(_syncPlaybackState);
    video = null;
    videoController = null;
    youtubeController = null;
    _restoring = false;
    notifyListeners();
    return controllers;
  }

  Future<void> close() async {
    final nativeController = videoController;
    final youtube = youtubeController;
    nativeController?.removeListener(_syncPlaybackState);
    video = null;
    videoController = null;
    youtubeController = null;
    _restoring = false;
    _isPlaying = false;
    _overlaySuppressed = false;
    _resumeAfterHidden = false;
    _hiddenReasons.clear();
    notifyListeners();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (nativeController != null) unawaited(nativeController.dispose());
      youtube?.close();
    });
  }

  Future<void> togglePlayback() async {
    final nativeController = videoController;
    final youtube = youtubeController;
    final shouldPlay = !_isPlaying;
    _isPlaying = shouldPlay;
    notifyListeners();
    if (nativeController != null) {
      if (shouldPlay) {
        await nativeController.play();
      } else {
        await nativeController.pause();
      }
    } else if (youtube != null) {
      if (shouldPlay) {
        await youtube.playVideo();
      } else {
        await youtube.pauseVideo();
      }
    }
  }

  void setHidden(String reason, bool hidden) {
    final wasHidden = _hiddenReasons.isNotEmpty;
    if (hidden) {
      _hiddenReasons.add(reason);
    } else {
      _hiddenReasons.remove(reason);
    }
    final isHidden = _hiddenReasons.isNotEmpty;
    if (wasHidden == isHidden) return;
    if (isHidden) {
      _resumeAfterHidden = _isPlaying;
      if (_isPlaying) unawaited(togglePlayback());
    } else {
      final shouldResume = _resumeAfterHidden && video != null;
      _resumeAfterHidden = false;
      if (shouldResume && !_isPlaying) unawaited(togglePlayback());
    }
    notifyListeners();
  }

  void setOverlaySuppressed(bool suppressed) {
    if (_overlaySuppressed == suppressed) return;
    _overlaySuppressed = suppressed;
    notifyListeners();
  }

  void openFullPlayer(BuildContext context) {
    final currentVideo = video;
    if (currentVideo == null || _restoring) return;
    _restoring = true;
    notifyListeners();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) => ViyouVideoPlayer(video: currentVideo),
            ),
          )
          .whenComplete(() {
            if (video?.id == currentVideo.id && _restoring) {
              _restoring = false;
              notifyListeners();
            }
          });
    });
  }

  void _syncPlaybackState() {
    final controller = videoController;
    if (controller == null || !controller.value.isInitialized) return;
    final isPlaying = controller.value.isPlaying;
    if (_isPlaying == isPlaying) return;
    _isPlaying = isPlaying;
    notifyListeners();
  }
}

class _MiniPlayerOverlay extends StatelessWidget {
  const _MiniPlayerOverlay();

  @override
  Widget build(BuildContext context) {
    final manager = _MiniPlayerManager.instance;
    return AnimatedBuilder(
      animation: manager,
      builder: (context, _) {
        final video = manager.video;
        if (!manager.shouldShow || video == null) {
          return const SizedBox.shrink();
        }
        final nativeController = manager.videoController;
        final youtubeController = manager.youtubeController;
        final safePadding = MediaQuery.paddingOf(context);
        final viewport = MediaQuery.sizeOf(context);
        final width = (viewport.width - 24).clamp(0.0, 380.0).toDouble();
        final height = (width * 0.29).clamp(88.0, 112.0).toDouble();
        final playerSize = Size(width, height);
        final position = manager.miniPlayerPosition(
          viewport: viewport,
          playerSize: playerSize,
          safePadding: safePadding,
        );
        return Positioned(
          left: position.dx,
          top: position.dy,
          width: width,
          height: height,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => manager.openFullPlayer(context),
            onPanUpdate: (details) => manager.moveMiniPlayer(
              details.delta,
              viewport: viewport,
              playerSize: playerSize,
              safePadding: safePadding,
            ),
            child: Material(
              color: const Color(0xff202020),
              elevation: 16,
              shadowColor: Colors.black.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  Row(
                    children: [
                      SizedBox(
                        width: height * 1.55,
                        height: height,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (nativeController != null)
                              IgnorePointer(
                                child: VideoPlayer(nativeController),
                              )
                            else if (youtubeController != null)
                              IgnorePointer(
                                child: YoutubePlayer(
                                  controller: youtubeController,
                                  aspectRatio: 16 / 9,
                                ),
                              )
                            else
                              const ColoredBox(color: Colors.black),
                            if (!manager.isPlaying)
                              const Center(
                                child: Icon(
                                  Icons.play_circle_fill_rounded,
                                  color: Colors.white,
                                  size: 34,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    video.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ),
                              Text(
                                video.author,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.grey[400],
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed: manager.togglePlayback,
                        tooltip: manager.isPlaying
                            ? 'Pause video'
                            : 'Play video',
                        icon: Icon(
                          manager.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                      ),
                      IconButton(
                        onPressed: manager.close,
                        tooltip: 'Close mini-player',
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                  if (nativeController != null)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ValueListenableBuilder<VideoPlayerValue>(
                        valueListenable: nativeController,
                        builder: (context, value, _) {
                          final duration = value.duration.inMilliseconds;
                          final progress = duration <= 0
                              ? 0.0
                              : (value.position.inMilliseconds / duration)
                                    .clamp(0.0, 1.0);
                          return LinearProgressIndicator(
                            value: progress,
                            minHeight: 2,
                            backgroundColor: Colors.white24,
                            valueColor: const AlwaysStoppedAnimation(
                              Color(0xfff59e0b),
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class ViyouApp extends StatelessWidget {
  const ViyouApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Viyou.in',
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xff050505),
        fontFamily: 'Arial',
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff6366f1),
          brightness: Brightness.dark,
        ),
      ),
      builder: (context, child) => Stack(
        fit: StackFit.expand,
        children: [if (child != null) child, const _MiniPlayerOverlay()],
      ),
      home: const ViyouEntryGate(),
    );
  }
}

class ViyouEntryGate extends StatelessWidget {
  const ViyouEntryGate({super.key});

  @override
  Widget build(BuildContext context) => StreamBuilder<User?>(
    stream: FirebaseAuth.instance.authStateChanges(),
    builder: (context, authSnapshot) {
      if (authSnapshot.connectionState == ConnectionState.waiting) {
        return const _ViyouLoadingScreen();
      }
      final user = authSnapshot.data;
      if (user == null) return const ViyouHomePage();

      return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: FirebaseFirestore.instance
            .collection('users')
            .doc(user.uid)
            .snapshots(),
        builder: (context, profileSnapshot) {
          if (profileSnapshot.connectionState == ConnectionState.waiting &&
              !profileSnapshot.hasData) {
            return const _ViyouLoadingScreen();
          }
          if (profileSnapshot.hasError) {
            return _ViyouGateError(user: user);
          }

          final profile = profileSnapshot.data?.data() ?? {};
          final name = '${profile['name'] ?? ''}'.trim();
          final username = '${profile['username'] ?? ''}'.trim();
          if (name.isEmpty || username.isEmpty) {
            return ViyouProfileSetupPage(
              key: ValueKey(user.uid),
              user: user,
              initialName: name.isEmpty ? user.displayName ?? '' : name,
              initialUsername: username,
              initialBio: '${profile['bio'] ?? ''}',
            );
          }
          return const ViyouHomePage();
        },
      );
    },
  );
}

class _ViyouLoadingScreen extends StatelessWidget {
  const _ViyouLoadingScreen();

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

class _ViyouGateError extends StatelessWidget {
  const _ViyouGateError({required this.user});

  final User user;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Could not load your profile. Check your connection and try again.',
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: () => FirebaseAuth.instance.signOut(),
              child: const Text('Sign out'),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<bool> _isUsernameAvailable(String username, String currentUid) async {
  final normalized = username.trim().toLowerCase();
  final matches = await FirebaseFirestore.instance
      .collection('users')
      .where('usernameLower', isEqualTo: normalized)
      .get();
  return matches.docs.every((document) => document.id == currentUid);
}

List<String> usernameLoginCandidatesForIdentifier(String identifier) {
  final normalized = identifier.trim().toLowerCase();
  return <String>{
    normalized,
    normalized.startsWith('@') ? normalized.substring(1) : '@$normalized',
  }.toList();
}

Future<String?> _resolveEmailLoginIdentifier(String identifier) async {
  final value = identifier.trim();
  if (RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(value)) return value;

  for (final username in usernameLoginCandidatesForIdentifier(value)) {
    final matches = await FirebaseFirestore.instance
        .collection('users')
        .where('usernameLower', isEqualTo: username)
        .limit(1)
        .get();
    if (matches.docs.isEmpty) continue;
    final email = matches.docs.first.data()['email'];
    if (email is String && email.trim().isNotEmpty) return email.trim();
  }
  return null;
}

class ViyouProfileSetupPage extends StatefulWidget {
  const ViyouProfileSetupPage({
    required this.user,
    required this.initialName,
    required this.initialUsername,
    required this.initialBio,
    super.key,
  });

  final User user;
  final String initialName;
  final String initialUsername;
  final String initialBio;

  @override
  State<ViyouProfileSetupPage> createState() => _ViyouProfileSetupPageState();
}

class _ViyouProfileSetupPageState extends State<ViyouProfileSetupPage> {
  late final _name = TextEditingController(text: widget.initialName);
  late final _username = TextEditingController(text: widget.initialUsername);
  late final _bio = TextEditingController(text: widget.initialBio);
  final _formKey = GlobalKey<FormState>();
  bool _saving = false;
  String? _errorMessage;

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    _bio.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _errorMessage = null;
    });

    final name = _name.text.trim();
    final username = _username.text.trim();
    try {
      if (!await _isUsernameAvailable(username, widget.user.uid)) {
        setState(() {
          _saving = false;
          _errorMessage = 'That Unique ID is already taken. Try another one.';
        });
        return;
      }

      await widget.user.updateDisplayName(name);
      await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.user.uid)
          .set({
            'name': name,
            'username': username,
            'usernameLower': username.toLowerCase(),
            'bio': _bio.text.trim(),
            'email': widget.user.email,
            'photoURL': widget.user.photoURL,
          }, SetOptions(merge: true));
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _errorMessage = 'Could not save your profile. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Set up your profile'),
      actions: [
        IconButton(
          tooltip: 'Sign out',
          onPressed: _saving ? null : () => FirebaseAuth.instance.signOut(),
          icon: const Icon(Icons.logout_rounded),
        ),
      ],
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(24),
              shrinkWrap: true,
              children: [
                const Text(
                  'Create your Viyou identity',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                const Text('Choose a name and a unique ID to continue.'),
                const SizedBox(height: 24),
                TextFormField(
                  controller: _name,
                  enabled: !_saving,
                  textCapitalization: TextCapitalization.words,
                  decoration: const InputDecoration(labelText: 'Name *'),
                  validator: (value) => value == null || value.trim().isEmpty
                      ? 'Name is required'
                      : null,
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _username,
                  enabled: !_saving,
                  maxLength: 30,
                  decoration: const InputDecoration(
                    labelText: 'Unique ID *',
                    prefixText: '@',
                  ),
                  validator: (value) {
                    final username = value?.trim() ?? '';
                    if (username.isEmpty) return 'Unique ID is required';
                    if (username.length > 30) {
                      return 'Unique ID can be at most 30 characters';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _bio,
                  enabled: !_saving,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'Bio (optional)',
                  ),
                ),
                if (_errorMessage != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _errorMessage!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Continue'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _ViyouSearchResult {
  const _ViyouSearchResult({
    required this.id,
    required this.kind,
    required this.data,
    required this.score,
    this.blog,
  });

  final String id;
  final String kind;
  final Map<String, dynamic> data;
  final int score;
  final BlogRecord? blog;
}

class ViyouSearchPage extends StatefulWidget {
  const ViyouSearchPage({super.key, this.initialQuery = ''});

  final String initialQuery;

  @override
  State<ViyouSearchPage> createState() => _ViyouSearchPageState();
}

class _ViyouSearchPageState extends State<ViyouSearchPage> {
  static final SpeechToText _speech = SpeechToText();
  static final ValueNotifier<bool> _speechListening = ValueNotifier(false);
  static Future<bool>? _speechInitialization;

  late final TextEditingController _queryController;
  Timer? _debounce;
  Future<List<_ViyouSearchResult>>? _resultsFuture;
  Future<List<_ViyouSearchResult>>? _suggestionsFuture;
  Future<List<_ViyouSearchResult>>? _fallbackRecommendationsFuture;
  String _selectedFilter = 'all';
  String _selectedSort = 'relevance';
  bool _showSuggestions = false;

  @override
  void initState() {
    super.initState();
    _queryController = TextEditingController(text: widget.initialQuery);
    if (widget.initialQuery.trim().isNotEmpty) {
      _resultsFuture = _search(widget.initialQuery);
    }
  }

  Future<List<_ViyouSearchResult>> _search(String rawQuery) async {
    final normalized = _normalizeSearchText(rawQuery);
    final firestore = FirebaseFirestore.instance;
    final collection = firestore.collection('blogs');
    if (normalized.isEmpty) {
      final recent = await collection
          .where('status', isEqualTo: 'published')
          .limit(40)
          .get();
      return recent.docs.map((document) {
        final blog = BlogRecord.fromDocument(document);
        return _ViyouSearchResult(
          id: document.id,
          kind: _kindForBlog(blog),
          data: document.data(),
          score: 0,
          blog: blog,
        );
      }).toList()..sort(
        (a, b) => _searchTimestamp(b.data).compareTo(_searchTimestamp(a.data)),
      );
    }

    final terms = _searchTerms(normalized);
    final firstTerm = terms.first;
    final userQueries = <Future<QuerySnapshot<Map<String, dynamic>>>>[
      firestore
          .collection('users')
          .where('usernameLower', isGreaterThanOrEqualTo: normalized)
          .where('usernameLower', isLessThan: '$normalized\uf8ff')
          .limit(30)
          .get(),
      firestore
          .collection('users')
          .where('nameLower', isGreaterThanOrEqualTo: normalized)
          .where('nameLower', isLessThan: '$normalized\uf8ff')
          .limit(30)
          .get(),
      firestore
          .collection('users')
          .where('searchKeywords', arrayContains: firstTerm)
          .limit(30)
          .get(),
    ];
    final blogQueries = <Future<QuerySnapshot<Map<String, dynamic>>>>[
      collection
          .where('titleLower', isGreaterThanOrEqualTo: normalized)
          .where('titleLower', isLessThan: '$normalized\uf8ff')
          .limit(30)
          .get(),
      collection
          .where('searchKeywords', arrayContains: firstTerm)
          .limit(30)
          .get(),
      collection.where('keywords', arrayContains: normalized).limit(30).get(),
    ];
    final playlistQueries = <Future<QuerySnapshot<Map<String, dynamic>>>>[
      firestore
          .collection('playlists')
          .where('searchKeywords', arrayContains: firstTerm)
          .limit(30)
          .get(),
      firestore
          .collection('playlists')
          .where('type', isEqualTo: 'flicks-drama')
          .where('visibility', isEqualTo: 'public')
          .where('status', isEqualTo: 'published')
          .limit(30)
          .get(),
      firestore
          .collection('playlists')
          .where('category', isEqualTo: 'Flicks Drama')
          .where('visibility', isEqualTo: 'public')
          .where('status', isEqualTo: 'published')
          .limit(30)
          .get(),
    ];
    final snapshots = await Future.wait([
      ...userQueries,
      ...blogQueries,
      ...playlistQueries,
    ]);
    final results = <String, _ViyouSearchResult>{};
    for (final document in snapshots[0].docs) {
      _addSearchCandidate(
        results,
        document.id,
        'account',
        document.data(),
        normalized,
        isUser: true,
        keyPrefix: 'account:',
      );
    }
    for (final document in snapshots[1].docs) {
      _addSearchCandidate(
        results,
        document.id,
        'account',
        document.data(),
        normalized,
        isUser: true,
        keyPrefix: 'account:',
      );
    }
    for (final document in snapshots[2].docs) {
      _addSearchCandidate(
        results,
        document.id,
        'account',
        document.data(),
        normalized,
        isUser: true,
        keyPrefix: 'account:',
      );
    }
    for (final snapshot
        in snapshots.skip(userQueries.length).take(blogQueries.length)) {
      for (final document in snapshot.docs) {
        final data = document.data();
        if (data['status'] != 'published' ||
            (data['visibility'] != null && data['visibility'] != 'public')) {
          continue;
        }
        final blog = BlogRecord.fromDocument(document);
        _addSearchCandidate(
          results,
          document.id,
          _kindForBlog(blog),
          data,
          normalized,
          blog: blog,
          keyPrefix: 'blog:',
        );
      }
    }
    for (final snapshot in snapshots.skip(
      userQueries.length + blogQueries.length,
    )) {
      for (final document in snapshot.docs) {
        final data = document.data();
        if (data['status'] != 'published' || data['visibility'] != 'public') {
          continue;
        }
        _addSearchCandidate(
          results,
          document.id,
          'flicks-drama',
          data,
          normalized,
          keyPrefix: 'drama:',
        );
      }
    }

    if (results.length < 5) {
      final recent = await collection
          .where('status', isEqualTo: 'published')
          .limit(120)
          .get();
      for (final document in recent.docs) {
        final blog = BlogRecord.fromDocument(document);
        _addSearchCandidate(
          results,
          document.id,
          _kindForBlog(blog),
          document.data(),
          normalized,
          blog: blog,
          keyPrefix: 'blog:',
        );
      }
    }
    final ranked = results.values.toList()
      ..sort((a, b) => b.score.compareTo(a.score));
    return ranked.take(50).toList();
  }

  String _normalizeSearchText(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'''[.,!?;:()\[\]{}"'“”‘’/\\_|+।-]+'''), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  List<String> _searchTerms(String query) {
    const ignoredWords = {
      'find',
      'search',
      'show',
      'please',
      'me',
      'the',
      'a',
      'an',
      'for',
      'with',
      'in',
      'on',
      'of',
      'and',
      'to',
      'hai',
      'hain',
      'ka',
      'ki',
      'ke',
      'mein',
      'mujhe',
      'dikhao',
      'batao',
      'chahiye',
      'karo',
      'kar',
      'do',
      'wala',
      'wali',
      'wale',
    };
    final terms = query
        .split(' ')
        .where((term) => term.length > 1 && !ignoredWords.contains(term))
        .toSet()
        .toList();
    return terms.isEmpty ? [query] : terms;
  }

  String _kindForBlog(BlogRecord post) => post.isFlicker
      ? 'flicks'
      : post.video != null || post.youtubeUrl != null
      ? 'videos'
      : 'blogs';

  void _addSearchCandidate(
    Map<String, _ViyouSearchResult> results,
    String id,
    String kind,
    Map<String, dynamic> data,
    String query, {
    bool isUser = false,
    BlogRecord? blog,
    String keyPrefix = '',
  }) {
    final score = _searchScore(data, query, isUser: isUser);
    if (score <= 0) return;
    results['$keyPrefix$id'] = _ViyouSearchResult(
      id: id,
      kind: kind,
      data: data,
      score: score,
      blog: blog,
    );
  }

  int _searchScore(
    Map<String, dynamic> data,
    String query, {
    bool isUser = false,
  }) {
    final fields = isUser
        ? [
            data['username'],
            data['usernameLower'],
            data['name'],
            data['nameLower'],
            data['bio'],
          ]
        : [
            data['title'],
            data['name'],
            data['firstEpisodeTitle'],
            data['description'],
            data['content'],
            data['author'],
            data['authorName'],
            data['category'],
            data['contentCategory'],
            data['searchKeywords'],
            data['keywords'],
            data['tags'],
          ];
    final texts = <String>[];
    for (final field in fields) {
      if (field is Iterable && field is! String) {
        texts.addAll(field.map((value) => '$value'.toLowerCase()));
      } else if (field != null) {
        texts.add('$field'.toLowerCase());
      }
    }
    final fieldTokens = texts
        .join(' ')
        .split(RegExp(r'[^a-z0-9_]+'))
        .where((token) => token.isNotEmpty)
        .toList();
    final queryTokens = _searchTerms(query);
    if (queryTokens.isEmpty || fieldTokens.isEmpty) return 0;
    var matchedTokens = 0;
    var typoMatches = 0;
    for (final term in queryTokens) {
      final exact = fieldTokens.contains(term);
      final prefix = fieldTokens.any((token) => token.startsWith(term));
      final typo =
          !exact &&
          !prefix &&
          term.length >= 3 &&
          fieldTokens.any((token) => _oneEditApart(term, token));
      if (!exact && !prefix && !typo) return 0;
      matchedTokens++;
      if (typo) typoMatches++;
    }
    final username = '${data['usernameLower'] ?? data['username'] ?? ''}'
        .toLowerCase();
    final title =
        '${data['title'] ?? data['name'] ?? data['firstEpisodeTitle'] ?? ''}'
            .toLowerCase();
    final normalizedQuery = _normalizeSearchText(query);
    if (isUser && username == normalizedQuery) return 1200;
    if (title == normalizedQuery) return 1150;
    if (title.startsWith(normalizedQuery)) return 1000;
    if (texts.join(' ').contains(normalizedQuery)) return 900;
    if (typoMatches > 0) return 450 - typoMatches * 25;
    return 700 + matchedTokens;
  }

  bool _oneEditApart(String left, String right) {
    if ((left.length - right.length).abs() > 1) return false;
    var leftIndex = 0;
    var rightIndex = 0;
    var edits = 0;
    while (leftIndex < left.length && rightIndex < right.length) {
      if (left[leftIndex] == right[rightIndex]) {
        leftIndex++;
        rightIndex++;
        continue;
      }
      edits++;
      if (edits > 1) return false;
      if (left.length > right.length) {
        leftIndex++;
      } else if (right.length > left.length) {
        rightIndex++;
      } else {
        leftIndex++;
        rightIndex++;
      }
    }
    if (leftIndex < left.length || rightIndex < right.length) edits++;
    return edits <= 1;
  }

  DateTime _searchTimestamp(Map<String, dynamic> data) {
    final value = data['date'] ?? data['createdAt'];
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    return DateTime.tryParse('$value') ??
        DateTime.fromMillisecondsSinceEpoch(0);
  }

  int _searchPopularity(_ViyouSearchResult result) {
    if (result.kind == 'account') {
      final override = result.data['followerCountOverride'];
      final followers = result.data['followers'];
      return override is num
          ? override.toInt()
          : followers is List
          ? followers.length
          : 0;
    }
    final views =
        result.data['views'] ??
        result.data['totalViews'] ??
        result.data['flicksDramaViews'];
    return views is num ? views.toInt() : 0;
  }

  int _searchLikes(_ViyouSearchResult result) {
    final likes = result.data['likes'];
    return likes is List
        ? likes.length
        : likes is num
        ? likes.toInt()
        : 0;
  }

  List<_ViyouSearchResult> _sortSearchResults(
    List<_ViyouSearchResult> results,
  ) {
    final sorted = List<_ViyouSearchResult>.of(results);
    sorted.sort((a, b) {
      if (_selectedSort == 'popular') {
        final byPopularity = _searchPopularity(
          b,
        ).compareTo(_searchPopularity(a));
        if (byPopularity != 0) return byPopularity;
        final byLikes = _searchLikes(b).compareTo(_searchLikes(a));
        if (byLikes != 0) return byLikes;
      } else if (_selectedSort == 'recent') {
        final byDate = _searchTimestamp(
          b.data,
        ).compareTo(_searchTimestamp(a.data));
        if (byDate != 0) return byDate;
      } else {
        final byRelevance = b.score.compareTo(a.score);
        if (byRelevance != 0) return byRelevance;
      }
      return _searchTimestamp(b.data).compareTo(_searchTimestamp(a.data));
    });
    return sorted;
  }

  List<_ViyouSearchResult> _filterSearchResults(
    List<_ViyouSearchResult> results,
  ) {
    final filtered = _selectedFilter == 'all'
        ? results
        : results.where((item) => item.kind == _selectedFilter).toList();
    return _sortSearchResults(filtered);
  }

  void _scheduleSearch(String value) {
    _debounce?.cancel();
    if (value.trim().isEmpty) {
      setState(() {
        _showSuggestions = false;
        _suggestionsFuture = null;
        _resultsFuture = null;
      });
      return;
    }
    setState(() {
      _showSuggestions = true;
    });
    _debounce = Timer(const Duration(milliseconds: 280), () {
      if (!mounted) return;
      setState(() {
        _suggestionsFuture = _loadSuggestions(value);
        _resultsFuture = _search(value);
      });
    });
  }

  Future<List<_ViyouSearchResult>> _loadSuggestions(String rawQuery) async {
    final query = _normalizeSearchText(rawQuery);
    if (query.isEmpty) return const <_ViyouSearchResult>[];
    final firestore = FirebaseFirestore.instance;
    final collection = firestore.collection('blogs');
    final firstTerm = _searchTerms(query).first;
    final snapshots = await Future.wait([
      collection
          .where('titleLower', isGreaterThanOrEqualTo: query)
          .where('titleLower', isLessThan: '$query\uf8ff')
          .limit(8)
          .get(),
      collection
          .where('searchKeywords', arrayContains: firstTerm)
          .limit(8)
          .get(),
      firestore
          .collection('users')
          .where('usernameLower', isGreaterThanOrEqualTo: query)
          .where('usernameLower', isLessThan: '$query\uf8ff')
          .limit(8)
          .get(),
      firestore
          .collection('users')
          .where('searchKeywords', arrayContains: firstTerm)
          .limit(8)
          .get(),
    ]);
    final results = <String, _ViyouSearchResult>{};
    for (final snapshot in snapshots.take(2)) {
      for (final document in snapshot.docs) {
        final data = document.data();
        if (data['status'] != 'published') continue;
        final blog = BlogRecord.fromDocument(document);
        _addSearchCandidate(
          results,
          document.id,
          _kindForBlog(blog),
          data,
          query,
          blog: blog,
          keyPrefix: 'blog:',
        );
      }
    }
    for (final snapshot in snapshots.skip(2)) {
      for (final document in snapshot.docs) {
        _addSearchCandidate(
          results,
          document.id,
          'account',
          document.data(),
          query,
          isUser: true,
          keyPrefix: 'account:',
        );
      }
    }
    final ranked = results.values.toList()
      ..sort((a, b) => b.score.compareTo(a.score));
    return ranked.take(6).toList();
  }

  Future<List<_ViyouSearchResult>> _loadSearchRecommendations() async {
    final firestore = FirebaseFirestore.instance;
    final snapshots = await Future.wait([
      firestore.collection('users').limit(30).get(),
      firestore
          .collection('playlists')
          .where('type', isEqualTo: 'flicks-drama')
          .where('visibility', isEqualTo: 'public')
          .where('status', isEqualTo: 'published')
          .limit(20)
          .get(),
      firestore
          .collection('playlists')
          .where('category', isEqualTo: 'Flicks Drama')
          .where('visibility', isEqualTo: 'public')
          .where('status', isEqualTo: 'published')
          .limit(20)
          .get(),
    ]);
    final users =
        snapshots[0].docs
            .map(
              (document) => _ViyouSearchResult(
                id: document.id,
                kind: 'account',
                data: document.data(),
                score: 0,
              ),
            )
            .toList()
          ..sort(
            (a, b) => _searchPopularity(b).compareTo(_searchPopularity(a)),
          );
    final dramas = <String, _ViyouSearchResult>{};
    for (final snapshot in snapshots.skip(1)) {
      for (final document in snapshot.docs) {
        dramas[document.id] = _ViyouSearchResult(
          id: document.id,
          kind: 'flicks-drama',
          data: document.data(),
          score: 0,
        );
      }
    }
    final sortedDramas = dramas.values.toList()
      ..sort((a, b) => _searchPopularity(b).compareTo(_searchPopularity(a)));
    return [...users.take(6), ...sortedDramas.take(8)];
  }

  Future<void> _toggleVoiceSearch() async {
    if (_speech.isListening) {
      await _speech.stop();
      _speechListening.value = false;
      return;
    }

    final allowed = await _requestAppPermission(
      context,
      Permission.microphone,
      title: 'Allow microphone access?',
      explanation:
          'Viyou uses your microphone only while you dictate a content search.',
    );
    if (!allowed || !mounted) return;

    try {
      final available = await (_speechInitialization ??= _speech.initialize(
        onStatus: (status) {
          _speechListening.value = status == SpeechToText.listeningStatus;
        },
        onError: (_) => _speechListening.value = false,
        options: [SpeechToText.androidNoBluetooth],
      ));
      if (!mounted) return;
      if (!available) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Voice search is unavailable on this device'),
          ),
        );
        return;
      }

      final systemLocale = await _speech.systemLocale();
      await _speech.listen(
        localeId: systemLocale?.localeId,
        listenFor: const Duration(seconds: 20),
        pauseFor: const Duration(seconds: 3),
        partialResults: true,
        cancelOnError: true,
        listenMode: ListenMode.search,
        onResult: (result) {
          final transcript = result.recognizedWords.trim();
          if (transcript.isNotEmpty && mounted) {
            _queryController.value = TextEditingValue(
              text: transcript,
              selection: TextSelection.collapsed(offset: transcript.length),
            );
            _scheduleSearch(transcript);
          }
          if (result.finalResult) _speechListening.value = false;
        },
      );
      _speechListening.value = _speech.isListening;
    } catch (error) {
      _speechListening.value = false;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Voice search could not start: $error')),
        );
      }
    }
  }

  @override
  void dispose() {
    if (_speech.isListening) unawaited(_speech.stop());
    _debounce?.cancel();
    _queryController.dispose();
    super.dispose();
  }

  Future<void> _openResult(List<_ViyouSearchResult> results, int index) async {
    final result = results[index];
    if (result.kind == 'account') {
      await _openCreatorProfilePage(context, result.id);
      return;
    }
    if (result.kind == 'flicks-drama') {
      await _openDramaPlaylistEpisode(context, result.id);
      return;
    }
    final post = result.blog;
    if (post == null) return;
    final dramaPlaylistId = result.data['dramaPlaylistId'];
    if (post.isFlicker &&
        result.data['isDramaEpisode'] == true &&
        dramaPlaylistId is String &&
        dramaPlaylistId.isNotEmpty) {
      await _openDramaPlaylistEpisode(
        context,
        dramaPlaylistId,
        episodeNumber: (result.data['episodeNumber'] as num?)?.toInt(),
      );
      return;
    }
    if (post.isFlicker) {
      final flicks = results
          .where((item) => item.kind == 'flicks' && item.blog != null)
          .map((item) => item.blog!)
          .toList();
      await Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => _SearchFlickViewerPage(
            flicks: flicks,
            initialIndex: flicks.indexOf(post),
          ),
        ),
      );
      return;
    }
    if (post.video != null || post.youtubeUrl != null) {
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: post)),
      );
      return;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => _SearchContentPage(blog: post)),
    );
  }

  void _applySuggestion(_ViyouSearchResult suggestion) {
    final query = suggestion.kind == 'account'
        ? '${suggestion.data['username'] ?? suggestion.data['name'] ?? ''}'
        : '${suggestion.data['title'] ?? suggestion.data['name'] ?? ''}';
    _queryController.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    setState(() {
      _showSuggestions = false;
      _resultsFuture = _search(query);
    });
  }

  Widget _searchResultTile(
    _ViyouSearchResult result,
    List<_ViyouSearchResult> allResults,
    int index,
  ) {
    final onTap = () => _openResult(allResults, index);
    if (result.kind == 'account') {
      final photo = result.data['photoURL'];
      final followers = _searchPopularity(result);
      return Card(
        child: ListTile(
          onTap: onTap,
          leading: CircleAvatar(
            backgroundImage: _creatorAvatarProvider(
              photo is String ? photo : null,
            ),
            child:
                _creatorAvatarProvider(photo is String ? photo : null) == null
                ? const Icon(Icons.person_outline_rounded)
                : null,
          ),
          title: Text(
            '${result.data['name'] ?? result.data['username'] ?? 'User'}',
          ),
          subtitle: Text(
            '@${result.data['username'] ?? ''} • $followers followers',
          ),
          trailing: _CreatorFollowButton(creatorUid: result.id),
        ),
      );
    }
    if (result.kind == 'flicks-drama') {
      final cover = result.data['coverImage'];
      final episodeCount = result.data['episodeCount'];
      return Card(
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          onTap: onTap,
          leading: SizedBox(
            width: 58,
            height: 72,
            child: cover is String && cover.isNotEmpty
                ? Image.network(
                    cover,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        const Icon(Icons.video_library_outlined),
                  )
                : const Icon(Icons.video_library_outlined),
          ),
          title: Text(
            '${result.data['name'] ?? result.data['firstEpisodeTitle'] ?? 'Flicks Drama'}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${episodeCount is num ? episodeCount.toInt() : 0} Episodes • ${_searchPopularity(result)} views',
          ),
        ),
      );
    }
    final blog = result.blog;
    if (blog == null) return const SizedBox.shrink();
    return _SearchResultTile(post: blog, onTap: onTap);
  }

  Widget _searchEmptyRecommendations() {
    _fallbackRecommendationsFuture ??= _loadSearchRecommendations();
    return FutureBuilder<List<_ViyouSearchResult>>(
      future: _fallbackRecommendationsFuture,
      builder: (context, snapshot) {
        final recommendations = snapshot.data ?? const [];
        final creators = recommendations
            .where((item) => item.kind == 'account')
            .toList();
        final dramas = recommendations
            .where((item) => item.kind == 'flicks-drama')
            .toList();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'No results found for "${_queryController.text.trim()}"',
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
            ),
            const SizedBox(height: 6),
            Text(
              'Explore trending Flicks Drama or popular creators.',
              style: TextStyle(color: Colors.grey[400]),
            ),
            if (snapshot.connectionState == ConnectionState.waiting)
              const Padding(
                padding: EdgeInsets.all(20),
                child: Center(child: CircularProgressIndicator()),
              ),
            if (dramas.isNotEmpty) ...[
              const Padding(
                padding: EdgeInsets.only(top: 18, bottom: 8),
                child: Text(
                  'Trending Flicks Drama',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              ...dramas.map(
                (item) => _searchResultTile(
                  item,
                  recommendations,
                  recommendations.indexOf(item),
                ),
              ),
            ],
            if (creators.isNotEmpty) ...[
              const Padding(
                padding: EdgeInsets.only(top: 18, bottom: 8),
                child: Text(
                  'Popular Creators',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              ...creators.map(
                (item) => _searchResultTile(
                  item,
                  recommendations,
                  recommendations.indexOf(item),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    const filters = [
      ('all', 'All'),
      ('flicks-drama', 'Flicks Drama'),
      ('videos', 'Videos'),
      ('flicks', 'Flicks'),
      ('blogs', 'Blogs'),
      ('account', 'Accounts'),
    ];
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 8,
        title: TextField(
          controller: _queryController,
          autofocus: widget.initialQuery.isEmpty,
          textInputAction: TextInputAction.search,
          onChanged: _scheduleSearch,
          onSubmitted: (value) => setState(() {
            _showSuggestions = false;
            _resultsFuture = _search(value);
          }),
          onTap: () {
            if (_queryController.text.trim().isNotEmpty) {
              setState(() => _showSuggestions = true);
            }
          },
          decoration: const InputDecoration(
            hintText: 'Search videos, creators, topics',
            border: InputBorder.none,
            prefixIcon: Icon(Icons.search_rounded),
          ),
        ),
        actions: [
          ValueListenableBuilder<bool>(
            valueListenable: _speechListening,
            builder: (context, listening, _) => IconButton(
              onPressed: _toggleVoiceSearch,
              tooltip: listening ? 'Stop voice search' : 'Voice search',
              icon: Icon(
                listening ? Icons.mic_rounded : Icons.mic_none_rounded,
                color: listening ? Colors.redAccent : null,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        children: [
          SizedBox(
            height: 48,
            child: Row(
              children: [
                Expanded(
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    children: [
                      for (final filter in filters)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: ChoiceChip(
                            label: Text(filter.$2),
                            selected: _selectedFilter == filter.$1,
                            onSelected: (_) =>
                                setState(() => _selectedFilter = filter.$1),
                          ),
                        ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Sort results',
                  initialValue: _selectedSort,
                  onSelected: (value) => setState(() => _selectedSort = value),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'relevance', child: Text('Relevance')),
                    PopupMenuItem(
                      value: 'popular',
                      child: Text('Most Popular'),
                    ),
                    PopupMenuItem(value: 'recent', child: Text('Recent')),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        const Icon(Icons.tune_rounded, size: 19),
                        const SizedBox(width: 4),
                        Text(
                          _selectedSort == 'popular'
                              ? 'Popular'
                              : _selectedSort == 'recent'
                              ? 'Recent'
                              : 'Filters',
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_showSuggestions && _suggestionsFuture != null)
            FutureBuilder<List<_ViyouSearchResult>>(
              future: _suggestionsFuture,
              builder: (context, snapshot) {
                final suggestions =
                    snapshot.data ?? const <_ViyouSearchResult>[];
                if (suggestions.isEmpty) return const SizedBox.shrink();
                return Material(
                  color: const Color(0xff151515),
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: suggestions.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final suggestion = suggestions[index];
                      final isAccount = suggestion.kind == 'account';
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          isAccount
                              ? Icons.person_outline_rounded
                              : Icons.search_rounded,
                          size: 20,
                        ),
                        title: Text(
                          '${suggestion.data[isAccount ? 'username' : 'title'] ?? suggestion.data['name'] ?? 'Untitled'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          isAccount
                              ? '${suggestion.data['name'] ?? 'Creator account'}'
                              : '${suggestion.data['author'] ?? ''} • ${suggestion.data['category'] ?? ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => _applySuggestion(suggestion),
                      );
                    },
                  ),
                );
              },
            ),
          Expanded(
            child: _resultsFuture == null
                ? const Center(child: Text('Search Viyou content'))
                : FutureBuilder<List<_ViyouSearchResult>>(
                    future: _resultsFuture,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snapshot.hasError) {
                        return Center(
                          child: Text('Search failed: ${snapshot.error}'),
                        );
                      }
                      final results =
                          snapshot.data ?? const <_ViyouSearchResult>[];
                      if (results.isEmpty) {
                        return _searchEmptyRecommendations();
                      }
                      final visibleResults = _filterSearchResults(results);
                      if (visibleResults.isEmpty) {
                        return Center(
                          child: Text(
                            'No ${_selectedFilter.replaceAll('-', ' ')} found for "${_queryController.text.trim()}".',
                          ),
                        );
                      }
                      return ListView.separated(
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
                        itemCount: visibleResults.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          return _searchResultTile(
                            visibleResults[index],
                            visibleResults,
                            index,
                          );
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _SearchResultTile extends StatelessWidget {
  const _SearchResultTile({required this.post, required this.onTap});

  final BlogRecord post;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final media = post.primaryImage;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              SizedBox(
                width: 128,
                height: 76,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: media == null || media.isEmpty
                      ? const ColoredBox(
                          color: Color(0xff202020),
                          child: Icon(Icons.play_circle_outline),
                        )
                      : media.startsWith('data:image/')
                      ? Image.memory(
                          base64Decode(media.substring(media.indexOf(',') + 1)),
                          fit: BoxFit.cover,
                        )
                      : Image.network(media, fit: BoxFit.cover),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      post.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 5),
                    InkWell(
                      onTap: post.authorUid == null
                          ? null
                          : () => _openCreatorProfilePage(
                              context,
                              post.authorUid,
                            ),
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              '${post.author} • ${post.category}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Colors.grey[400],
                                fontSize: 12,
                              ),
                            ),
                          ),
                          if (post.authorVerified)
                            const Padding(
                              padding: EdgeInsets.only(left: 4),
                              child: Icon(
                                Icons.verified_rounded,
                                color: Color(0xff1da1f2),
                                size: 14,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      post.isFlicker
                          ? '${post.viewsCount} views • Flick'
                          : post.video != null || post.youtubeUrl != null
                          ? '${post.viewsCount} views • Video'
                          : 'Blog',
                      style: TextStyle(color: Colors.grey[500], fontSize: 11),
                    ),
                  ],
                ),
              ),
              _CreatorFollowButton(creatorUid: post.authorUid),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ),
    );
  }
}

class _SearchFlickViewerPage extends StatefulWidget {
  const _SearchFlickViewerPage({
    required this.flicks,
    required this.initialIndex,
  });

  final List<BlogRecord> flicks;
  final int initialIndex;

  @override
  State<_SearchFlickViewerPage> createState() => _SearchFlickViewerPageState();
}

class _SearchFlickViewerPageState extends State<_SearchFlickViewerPage> {
  late final PageController _controller;
  late int _activeIndex;
  bool _isPinching = false;

  @override
  void initState() {
    super.initState();
    _MiniPlayerManager.instance.setHidden('searchFlicks', true);
    _activeIndex = widget.initialIndex.clamp(0, widget.flicks.length - 1);
    _controller = PageController(initialPage: _activeIndex);
  }

  @override
  void dispose() {
    _controller.dispose();
    _MiniPlayerManager.instance.setHidden('searchFlicks', false);
    super.dispose();
  }

  void _onPinchChanged(bool isPinching) {
    if (_isPinching == isPinching) return;
    setState(() => _isPinching = isPinching);
    if (!isPinching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.hasClients) {
          _controller.jumpToPage(_activeIndex);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: const Text('Flicks'),
      ),
      body: PageView.builder(
        controller: _controller,
        scrollDirection: Axis.vertical,
        physics: _isPinching
            ? const NeverScrollableScrollPhysics()
            : const PageScrollPhysics(),
        itemCount: widget.flicks.length,
        onPageChanged: (index) {
          if (_isPinching) {
            if (index != _activeIndex) _controller.jumpToPage(_activeIndex);
            return;
          }
          setState(() => _activeIndex = index);
        },
        itemBuilder: (context, index) => _FlickPage(
          blog: widget.flicks[index],
          isActive: index == _activeIndex,
          onPinchChanged: _onPinchChanged,
        ),
      ),
    );
  }
}

class _SearchContentPage extends StatelessWidget {
  const _SearchContentPage({required this.blog});

  final BlogRecord blog;

  @override
  Widget build(BuildContext context) {
    final image = blog.primaryImage;
    return Scaffold(
      appBar: AppBar(title: const Text('Content')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          Text(
            blog.title,
            style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: blog.authorUid == null
                      ? null
                      : () => _openCreatorProfilePage(context, blog.authorUid),
                  borderRadius: BorderRadius.circular(24),
                  child: Row(
                    children: [
                      _CreatorAvatar(
                        creatorUid: blog.authorUid,
                        fallbackPhoto: blog.authorPhoto,
                        name: blog.author,
                        radius: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                '${blog.author} • ${blog.category}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: Colors.grey[400]),
                              ),
                            ),
                            if (blog.authorVerified)
                              const Padding(
                                padding: EdgeInsets.only(left: 4),
                                child: Icon(
                                  Icons.verified_rounded,
                                  color: Color(0xff1da1f2),
                                  size: 15,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              _CreatorFollowButton(creatorUid: blog.authorUid),
            ],
          ),
          if (image != null && image.isNotEmpty) ...[
            const SizedBox(height: 18),
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: image.startsWith('data:image/')
                  ? Image.memory(
                      base64Decode(image.substring(image.indexOf(',') + 1)),
                      fit: BoxFit.cover,
                    )
                  : Image.network(image, fit: BoxFit.cover),
            ),
          ],
          const SizedBox(height: 18),
          Text(
            blog.content.isEmpty ? 'No description available.' : blog.content,
            style: const TextStyle(fontSize: 16, height: 1.55),
          ),
          const SizedBox(height: 22),
          BlogComments(blog: blog),
        ],
      ),
    );
  }
}

class ViyouHomePage extends StatefulWidget {
  const ViyouHomePage({super.key});

  @override
  State<ViyouHomePage> createState() => _ViyouHomePageState();
}

class _ViyouHomePageState extends State<ViyouHomePage> {
  int _selectedTab = 0;
  int _flicksMode = 0;
  int _currentFlickIndex = 0;
  bool _flickGestureActive = false;
  String _selectedCategory = 'All';
  String _selectedFeedMode = 'all';
  int _profileSection = 0;
  final Set<String> _likedBlogIds = <String>{};
  final Map<String, int> _likeCounts = <String, int>{};
  final Set<int> _visitedTabs = <int>{0};
  final Map<String, Future<QuerySnapshot<Map<String, dynamic>>>>
  _profileCollectionFutures = {};
  late Future<List<BlogRecord>> _blogsFuture;
  Future<List<BlogRecord>>? _flicksFuture;
  late Future<List<BlogRecord>> _flickSuggestionsFuture;
  Future<List<FlicksDramaPlaylist>>? _flicksDramaFuture;
  Future<UserProfile>? _profileFuture;
  Future<List<FlicksDramaPlaylist>>? _profileDramaFuture;
  String? _profileUserId;
  late Future<List<List<Map<String, dynamic>>>> _storiesFuture;
  late Future<List<Map<String, dynamic>>> _adsFuture;
  final _searchController = TextEditingController();
  final _messageSearchController = TextEditingController();
  final ScrollController _homeScrollController = ScrollController();
  final PageController _flicksPageController = PageController();

  final _categories = const [
    'All',
    'Entertainment',
    'Music',
    'Vlogs',
    'Gaming',
    'Education',
    'Sports',
    'News & Politics',
    'Science & Technology',
    'Comedy',
    'Travel & Events',
    'Fashion & Beauty',
    'Food',
    'Devotional',
    'Gym & Fitness',
    'Health',
    'Podcasts',
    'Others',
  ];

  @override
  void initState() {
    super.initState();
    _blogsFuture = _loadBlogs();
    _flickSuggestionsFuture = _loadHomeFlickSuggestions();
    _storiesFuture = _loadStoryGroups();
    _adsFuture = _loadActiveInFeedAds();
  }

  Future<String?> _compressProfileImage(XFile file) async {
    final decoded = img.decodeImage(await file.readAsBytes());
    if (decoded == null) return null;
    final square = img.copyResizeCropSquare(decoded, size: 320);
    var quality = 85;
    List<int> encoded = img.encodeJpg(square, quality: quality);
    while (encoded.length > 100000 && quality > 15) {
      quality -= 5;
      encoded = img.encodeJpg(square, quality: quality);
    }
    if (encoded.length > 100000) return null;
    return 'data:image/jpeg;base64,${base64Encode(encoded)}';
  }

  Future<void> _changeProfilePhoto() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final file = await _pickImageWithCameraChoice(
      context,
      purpose: 'take your profile photo',
    );
    if (file == null) return;
    final dataUrl = await _compressProfileImage(file);
    if (dataUrl == null) {
      if (mounted)
        _showMessage(context, 'Image could not be compressed below 100 KB');
      return;
    }
    await FirebaseFirestore.instance.collection('users').doc(user.uid).set({
      'photoURL': dataUrl,
    }, SetOptions(merge: true));
    _updateCreatorPhotoCache(user.uid, dataUrl);
    if (!mounted) return;
    setState(() {
      _profileUserId = user.uid;
      _profileFuture = _loadProfile();
    });
    _showMessage(context, 'Profile photo updated');
  }

  Future<void> _savePostToPlaylist(BlogRecord blog) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final playlists = await FirebaseFirestore.instance
        .collection('playlists')
        .where('authorUid', isEqualTo: user.uid)
        .get();
    if (!mounted) return;
    if (playlists.docs.isEmpty) {
      _showMessage(context, 'Create a playlist first from your profile');
      return;
    }
    final selected = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                'Save to playlist',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
            ...playlists.docs.map(
              (playlist) => ListTile(
                leading: const Icon(Icons.playlist_play_rounded),
                title: Text('${playlist.data()['name'] ?? 'Playlist'}'),
                onTap: () => Navigator.pop(sheetContext, playlist.id),
              ),
            ),
          ],
        ),
      ),
    );
    if (selected == null) return;
    await FirebaseFirestore.instance
        .collection('playlists')
        .doc(selected)
        .update({
          'items': FieldValue.arrayUnion([blog.id]),
        });
    if (mounted) _showMessage(context, 'Added to playlist');
  }

  Future<void> _copyPostLink(BlogRecord blog) async {
    final view = blog.isFlicker
        ? 'flick'
        : blog.video != null || blog.youtubeUrl != null
        ? 'watch'
        : 'blog';
    final link = _viyouContentUri(view, blog.id);
    await Clipboard.setData(ClipboardData(text: link.toString()));
    if (mounted) _showMessage(context, 'Link copied');
  }

  Future<void> _createPlaylistFromProfile() async {
    if (FirebaseAuth.instance.currentUser == null) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => const ViyouPlaylistsPage()),
    );
  }

  Future<void> _showScheduledContent() async {
    if (FirebaseAuth.instance.currentUser == null) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => const ViyouScheduledPage()),
    );
  }

  Future<void> _openConnections(String field) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ViyouConnectionsPage(userId: user.uid, field: field),
      ),
    );
  }

  Widget _profileActionChip({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) => ActionChip(
    avatar: Icon(icon, size: 18),
    label: Text(label),
    onPressed: onPressed,
  );

  Widget _storyToolButton({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          width: 72,
          height: 56,
          margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: active
                ? const Color(0xfff59e0b)
                : Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 22, color: active ? Colors.black : Colors.white),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: active ? Colors.black : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _storyAlignButton(
    String label,
    IconData icon,
    VoidCallback onPressed,
  ) {
    return Expanded(
      child: TextButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        label: Text(label),
      ),
    );
  }

  Widget _profileTabChip(int value, IconData icon, String label) {
    final selected = _profileSection == value;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        selected: selected,
        avatar: Icon(icon, size: 17),
        label: Text(label),
        selectedColor: const Color(0xfff59e0b),
        labelStyle: TextStyle(
          color: selected ? Colors.black : Colors.white,
          fontWeight: FontWeight.w700,
        ),
        onSelected: (_) => setState(() => _profileSection = value),
      ),
    );
  }

  Future<List<BlogRecord>> _loadBlogs({
    String feedMode = 'all',
    String category = 'All',
  }) async {
    Query<Map<String, dynamic>> query = FirebaseFirestore.instance.collection(
      'blogs',
    );
    if (feedMode != 'all') {
      query = query.where('status', isEqualTo: 'published');
    }
    if (feedMode == 'all' && category != 'All') {
      query = query.where('category', isEqualTo: category);
    }
    final currentUser = FirebaseAuth.instance.currentUser;
    var followedUsers = const <String>[];
    if (feedMode == 'following') {
      if (currentUser == null) return const <BlogRecord>[];
      final followStore = _CreatorFollowStore.instance;
      await followStore.ensureLoaded();
      followedUsers = followStore.followingUserIds.take(30).toList();
      if (followedUsers.isEmpty) return const <BlogRecord>[];
      query = query.where('authorUid', whereIn: followedUsers);
    }

    final userSnapshot = currentUser == null
        ? null
        : await FirebaseFirestore.instance
              .collection('users')
              .doc(currentUser.uid)
              .get();
    final userData = userSnapshot?.data();
    final blockedUsers = <String>{
      ...List<String>.from(userData?['blockedUsers'] ?? const <String>[]),
      ...List<String>.from(userData?['blockedBy'] ?? const <String>[]),
    };
    final preferencesFuture = feedMode == 'all'
        ? _loadHomeFeedPreferences(currentUser?.uid, userSnapshot?.data())
        : null;
    final blogs = <BlogRecord>[];
    final verifiedAuthors = <String, bool>{};
    QueryDocumentSnapshot<Map<String, dynamic>>? lastDocument;
    var hasMore = true;
    const pageSize = 40;
    while (hasMore && blogs.length < 30) {
      var pageQuery = query.orderBy('date', descending: true).limit(pageSize);
      if (lastDocument != null) {
        pageQuery = pageQuery.startAfterDocument(lastDocument);
      }
      final snapshot = await pageQuery.get();
      if (snapshot.docs.isEmpty) break;
      lastDocument = snapshot.docs.last;
      hasMore = snapshot.docs.length == pageSize;
      final pageBlogs = snapshot.docs.map(BlogRecord.fromDocument).toList();
      if (feedMode == 'verified') {
        await _loadVerifiedAuthors(
          pageBlogs
              .where((blog) => !blog.authorVerified)
              .map((blog) => blog.authorUid)
              .whereType<String>()
              .where((userId) => !verifiedAuthors.containsKey(userId))
              .toSet(),
          verifiedAuthors,
        );
      }
      for (final blog in pageBlogs) {
        if (blog.status != 'published' ||
            blog.isFlicker ||
            blog.visibility == 'unlisted' ||
            blockedUsers.contains(blog.authorUid) ||
            (feedMode == 'following' &&
                !followedUsers.contains(blog.authorUid)) ||
            (feedMode == 'verified' &&
                !blog.authorVerified &&
                verifiedAuthors[blog.authorUid] != true) ||
            (feedMode == 'blogsOnly' && _hasVideoContent(blog)) ||
            (feedMode == 'videosOnly' && !_hasVideoContent(blog))) {
          continue;
        }
        blogs.add(blog);
        if (blogs.length == 30) break;
      }
    }
    if (feedMode != 'all' || blogs.isEmpty) return blogs;
    final preferences = await preferencesFuture!;
    return _arrangeHomeFeed(
      blogs,
      interestCategories: preferences.categories,
      watchedBlogIds: preferences.watchedBlogIds,
    );
  }

  Future<void> _loadVerifiedAuthors(
    Set<String> authorIds,
    Map<String, bool> verifiedAuthors,
  ) async {
    if (authorIds.isEmpty) return;
    final ids = authorIds.toList();
    for (var start = 0; start < ids.length; start += 30) {
      final pageIds = ids.skip(start).take(30).toList();
      final snapshot = await FirebaseFirestore.instance
          .collection('users')
          .where(FieldPath.documentId, whereIn: pageIds)
          .get();
      final profiles = {
        for (final profile in snapshot.docs) profile.id: profile.data(),
      };
      for (final userId in pageIds) {
        final profile = profiles[userId];
        final followers = profile?['followers'];
        final followerCountOverride = profile?['followerCountOverride'];
        final followerCount = followerCountOverride is num
            ? followerCountOverride.toInt()
            : followers is List
            ? followers.length
            : followers is num
            ? followers.toInt()
            : 0;
        verifiedAuthors[userId] =
            profile?['isVerified'] == true || followerCount >= 200;
      }
    }
  }

  bool _hasVideoContent(BlogRecord blog) =>
      (blog.video?.trim().isNotEmpty ?? false) ||
      (blog.youtubeUrl?.trim().isNotEmpty ?? false);

  Future<({Set<String> categories, Set<String> watchedBlogIds})>
  _loadHomeFeedPreferences(
    String? userId,
    Map<String, dynamic>? userData,
  ) async {
    final categories = <String>{};
    final watchedBlogIds = <String>{};

    void addCategories(dynamic value) {
      if (value is String && value.trim().isNotEmpty) {
        categories.add(value.trim());
      } else if (value is List) {
        categories.addAll(
          value
              .whereType<String>()
              .map((item) => item.trim())
              .where((item) => item.isNotEmpty),
        );
      }
    }

    addCategories(userData?['interests']);
    addCategories(userData?['preferredCategories']);
    if (userId == null) {
      return (categories: categories, watchedBlogIds: watchedBlogIds);
    }

    try {
      final userReference = FirebaseFirestore.instance
          .collection('users')
          .doc(userId);
      final snapshots = await Future.wait([
        FirebaseFirestore.instance
            .collection('blogs')
            .where('likes', arrayContains: userId)
            .limit(50)
            .get(),
        userReference
            .collection('watchHistory')
            .orderBy('viewedAt', descending: true)
            .limit(50)
            .get(),
      ]);
      final likedPosts = snapshots[0];
      final watchHistory = snapshots[1];
      for (final post in likedPosts.docs) {
        final category = post.data()['category'];
        if (category is String && category.trim().isNotEmpty) {
          categories.add(category.trim());
        }
      }
      for (final historyItem in watchHistory.docs) {
        final data = historyItem.data();
        final blogId = data['blogId'];
        watchedBlogIds.add(
          blogId is String && blogId.isNotEmpty ? blogId : historyItem.id,
        );
        final category = data['category'];
        if (category is String && category.trim().isNotEmpty) {
          categories.add(category.trim());
        }
      }
    } catch (error) {
      debugPrint('Could not load home feed preferences: $error');
    }

    return (categories: categories, watchedBlogIds: watchedBlogIds);
  }

  List<BlogRecord> _arrangeHomeFeed(
    List<BlogRecord> posts, {
    required Set<String> interestCategories,
    required Set<String> watchedBlogIds,
  }) {
    final remaining = List<BlogRecord>.of(posts)..shuffle();
    if (remaining.length < 2 || interestCategories.isEmpty) return remaining;

    final interests = remaining
        .where((post) => interestCategories.contains(post.category))
        .toList();
    final videoPosts = remaining
        .where((post) => (post.video != null || post.youtubeUrl != null))
        .toList();
    final outsideInterestVideos = videoPosts
        .where((post) => !interestCategories.contains(post.category))
        .toList();
    final unseenDiscoveries = outsideInterestVideos
        .where((post) => !watchedBlogIds.contains(post.id))
        .toList();
    final unseenVideos = videoPosts
        .where((post) => !watchedBlogIds.contains(post.id))
        .toList();
    final discoveryPool = unseenDiscoveries.isNotEmpty
        ? unseenDiscoveries
        : unseenVideos.isNotEmpty
        ? unseenVideos
        : outsideInterestVideos.isNotEmpty
        ? outsideInterestVideos
        : videoPosts;

    final arranged = <BlogRecord>[];
    final firstPost = remaining.removeAt(0);
    arranged.add(firstPost);
    interests.removeWhere((post) => post.id == firstPost.id);
    discoveryPool.removeWhere((post) => post.id == firstPost.id);

    while (interests.isNotEmpty || discoveryPool.isNotEmpty) {
      for (var count = 0; count < 2 && interests.isNotEmpty; count++) {
        final post = interests.removeAt(0);
        discoveryPool.removeWhere((item) => item.id == post.id);
        remaining.removeWhere((item) => item.id == post.id);
        arranged.add(post);
      }
      if (discoveryPool.isNotEmpty) {
        final post = discoveryPool.removeAt(0);
        interests.removeWhere((item) => item.id == post.id);
        remaining.removeWhere((item) => item.id == post.id);
        arranged.add(post);
      }
    }

    arranged.addAll(remaining);
    return arranged;
  }

  Future<List<BlogRecord>> _loadFlicks({
    int limit = 100,
    bool shuffleResults = true,
  }) async {
    final currentUser = FirebaseAuth.instance.currentUser;
    final currentUserDocFuture = currentUser == null
        ? Future<DocumentSnapshot<Map<String, dynamic>>?>.value()
        : FirebaseFirestore.instance
              .collection('users')
              .doc(currentUser.uid)
              .get()
              .then((snapshot) => snapshot);
    final flicksFuture = FirebaseFirestore.instance
        .collection('blogs')
        .where('isFlicker', isEqualTo: true)
        .orderBy('date', descending: true)
        .limit(limit)
        .get();
    final currentUserDoc = await currentUserDocFuture;
    final currentUserData = currentUserDoc?.data();
    final blockedByMe = <String>{
      ...List<String>.from(
        currentUserData?['blockedUsers'] ?? const <dynamic>[],
      ),
      ...List<String>.from(currentUserData?['blockedBy'] ?? const <dynamic>[]),
    };

    final snapshot = await flicksFuture;

    final allFlicks = snapshot.docs
        .map(BlogRecord.fromDocument)
        .where(
          (blog) =>
              blog.status == 'published' &&
              !blockedByMe.contains(blog.authorUid) &&
              (hasPlayableMediaSource(blog.video) ||
                  hasPlayableMediaSource(blog.youtubeUrl)),
        )
        .toList();

    if (shuffleResults) allFlicks.shuffle();
    return allFlicks;
  }

  Future<List<BlogRecord>> _loadHomeFlickSuggestions() async {
    final flicks = await _loadFlicks(limit: 30, shuffleResults: false);
    if (flicks.length <= 2) return flicks;
    final newest = flicks.take(2).toList();
    final randomPool = flicks.skip(2).toList()..shuffle();
    return [...newest, ...randomPool.take(3)];
  }

  Future<List<FlicksDramaPlaylist>> _loadHomeDramaSuggestions() =>
      _flicksDramaFuture ??= loadFlicksDramaPlaylists(includeDemos: true);

  Future<UserProfile> _loadProfile() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return UserProfile.empty;
    final profileFuture = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final postsFuture = FirebaseFirestore.instance
        .collection('blogs')
        .where('authorUid', isEqualTo: user.uid)
        .limit(30)
        .get();
    final snapshot = await profileFuture;
    final postsSnapshot = await postsFuture;
    _updateCreatorPhotoCache(
      user.uid,
      '${snapshot.data()?['photoURL'] ?? user.photoURL ?? ''}',
    );
    final posts = postsSnapshot.docs.map(BlogRecord.fromDocument).toList();
    return UserProfile.fromDocument(snapshot, user, posts);
  }

  void _selectTab(int index) {
    _MiniPlayerManager.instance.setHidden('flicksTab', index == 1);
    if (index == 1) _flicksFuture ??= _loadFlicks();
    if (index == 4) {
      final userId = FirebaseAuth.instance.currentUser?.uid;
      if (_profileUserId != userId || _profileFuture == null) {
        _profileUserId = userId;
        _profileFuture = _loadProfile();
        _profileDramaFuture = userId == null
            ? Future.value(const <FlicksDramaPlaylist>[])
            : loadFlicksDramaPlaylists(authorUid: userId, includePrivate: true);
      }
    }
    if (index == 0 && _selectedTab == 0) {
      if (_homeScrollController.hasClients) {
        _homeScrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    _visitedTabs.add(index);
    setState(() => _selectedTab = index);
  }

  Future<void> _selectFeedMode(String feedMode) async {
    if (feedMode == 'following' && FirebaseAuth.instance.currentUser == null) {
      await _showAuthDialog();
      return;
    }
    if (_selectedFeedMode == feedMode) return;
    setState(() {
      _selectedFeedMode = feedMode;
      _blogsFuture = _loadBlogs(
        feedMode: feedMode,
        category: _selectedCategory,
      );
    });
  }

  Future<void> _refreshHome() async {
    setState(() {
      _blogsFuture = _loadBlogs(
        feedMode: _selectedFeedMode,
        category: _selectedCategory,
      );
      _flickSuggestionsFuture = _loadHomeFlickSuggestions();
      _flicksDramaFuture = loadFlicksDramaPlaylists(includeDemos: true);
      if (_flicksFuture != null) _flicksFuture = _loadFlicks();
      _storiesFuture = _loadStoryGroups();
      _adsFuture = _loadActiveInFeedAds();
    });
    await _blogsFuture;
    await _flickSuggestionsFuture;
    await _flicksDramaFuture!;
    if (_flicksFuture != null) await _flicksFuture!;
    await _storiesFuture;
    await _adsFuture;
  }

  Future<void> _refreshProfile() async {
    setState(() {
      _profileCollectionFutures.clear();
      _profileUserId = FirebaseAuth.instance.currentUser?.uid;
      _profileFuture = _loadProfile();
      _profileDramaFuture = _profileUserId == null
          ? Future.value(const <FlicksDramaPlaylist>[])
          : loadFlicksDramaPlaylists(
              authorUid: _profileUserId,
              includePrivate: true,
            );
    });
    await _profileFuture;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _messageSearchController.dispose();
    _homeScrollController.dispose();
    _flicksPageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= 850;
        return Scaffold(
          appBar: _buildHeader(isDesktop),
          body: SafeArea(
            top: false,
            bottom: false,
            child: IndexedStack(
              index: _selectedTab,
              children: List<Widget>.generate(5, (index) {
                if (!_visitedTabs.contains(index)) {
                  return const SizedBox.shrink();
                }
                return switch (index) {
                  0 => _buildHome(isDesktop),
                  1 => _buildFlicks(),
                  3 => _buildMessages(),
                  4 => _buildProfile(),
                  _ => _buildPlaceholderTab(),
                };
              }),
            ),
          ),
          bottomNavigationBar: isDesktop ? null : _buildBottomNavigation(),
        );
      },
    );
  }

  Widget _buildNotificationsButton() => IconButton(
    onPressed: _showNotifications,
    icon: const Icon(Icons.notifications_none_rounded),
    tooltip: 'Notifications',
  );

  Future<void> _showNotifications() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      await _showAuthDialog();
      return;
    }
    await _requestAppPermission(
      context,
      Permission.notification,
      title: 'Allow notifications?',
      explanation:
          'Enable notifications to hear about new messages and activity on Viyou. You can change this later in app settings.',
    );
    if (!mounted) return;
    final snapshot = await FirebaseFirestore.instance
        .collection('notifications')
        .where('recipientUid', isEqualTo: user.uid)
        .limit(50)
        .get();
    final notifications = snapshot.docs.toList()
      ..sort((a, b) {
        final aDate = '${a.data()['date'] ?? ''}';
        final bDate = '${b.data()['date'] ?? ''}';
        return bDate.compareTo(aDate);
      });
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * .72,
          child: Column(
            children: [
              const ListTile(
                leading: Icon(Icons.notifications_active_outlined),
                title: Text(
                  'Notifications',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              Expanded(
                child: notifications.isEmpty
                    ? const Center(child: Text('No notifications yet'))
                    : ListView.builder(
                        itemCount: notifications.length,
                        itemBuilder: (context, index) {
                          final data = notifications[index].data();
                          return ListTile(
                            leading: Icon(
                              data['type'] == 'follow'
                                  ? Icons.person_add_alt_1_rounded
                                  : Icons.favorite_border_rounded,
                              color: const Color(0xffff0050),
                            ),
                            title: Text(
                              '${data['senderName'] ?? 'Someone'} ${data['type'] == 'follow' ? 'started following you' : 'liked your content'}',
                            ),
                            subtitle: Text('${data['blogTitle'] ?? ''}'),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildHeader(bool isDesktop) {
    return AppBar(
      elevation: 0,
      backgroundColor: const Color(0xff0f0f0f),
      titleSpacing: isDesktop ? 22 : 14,
      title: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => ViyouSettingsHubPage(onLogin: _showAuthDialog),
              ),
            ),
            icon: const Icon(Icons.settings_outlined, size: 25),
            tooltip: 'Settings',
          ),
          const SizedBox(width: 4),
          Image.asset(
            'assets/viyou_logo.png',
            width: 30,
            height: 30,
            fit: BoxFit.contain,
          ),
          const SizedBox(width: 8),
          const Text(
            'Viyou.in',
            style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1),
          ),
        ],
      ),
      actions: [
        if (isDesktop) SizedBox(width: 360, child: _searchField()),
        if (!isDesktop)
          IconButton(
            onPressed: () => _openSearchPage(),
            icon: const Icon(Icons.search_rounded),
            tooltip: 'Search',
          ),
        _buildNotificationsButton(),
      ],
    );
  }

  Widget _searchField() {
    return TextField(
      controller: _searchController,
      textInputAction: TextInputAction.search,
      onSubmitted: (value) => _openSearchPage(initialQuery: value),
      decoration: InputDecoration(
        hintText: 'Search',
        prefixIcon: const Icon(Icons.search_rounded, size: 20),
        filled: true,
        fillColor: const Color(0xff181818),
        contentPadding: const EdgeInsets.symmetric(horizontal: 18),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(24),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  Future<void> _openSearchPage({String initialQuery = ''}) async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ViyouSearchPage(initialQuery: initialQuery),
      ),
    );
  }

  Widget _buildHome(bool isDesktop) {
    return RefreshIndicator(
      onRefresh: _refreshHome,
      child: CustomScrollView(
        controller: _homeScrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              isDesktop ? 28 : 14,
              20,
              isDesktop ? 28 : 14,
              0,
            ),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1220),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildStories(),
                      const SizedBox(height: 28),
                      _buildFlickSuggestions(),
                      const SizedBox(height: 8),
                      _sectionTitle(
                        'Latest from creators',
                        Icons.auto_awesome_rounded,
                        const Color(0xff6366f1),
                      ),
                      const SizedBox(height: 14),
                      _buildCategories(),
                      const SizedBox(height: 18),
                      _buildFeedFilters(),
                      const SizedBox(height: 18),
                    ],
                  ),
                ),
              ),
            ),
          ),
          _buildLiveFeed(isDesktop),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 20, 14, 100),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: Text(
                  '© Viyou.in  Empowering Creators',
                  style: TextStyle(color: Colors.grey[600], fontSize: 12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLiveFeed(bool isDesktop) => FutureBuilder<List<BlogRecord>>(
    future: _blogsFuture,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return SliverToBoxAdapter(
          child: _emptyState('Unable to load posts. Pull down to retry.'),
        );
      }
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const SliverToBoxAdapter(
          child: Center(child: CircularProgressIndicator()),
        );
      }
      final blogs = snapshot.data ?? const <BlogRecord>[];
      final filtered = _selectedCategory == 'All'
          ? blogs
          : blogs.where((blog) => blog.category == _selectedCategory).toList();
      if (filtered.isEmpty) {
        return SliverToBoxAdapter(
          child: FutureBuilder<List<FlicksDramaPlaylist>>(
            future: _loadHomeDramaSuggestions(),
            builder: (context, dramaSnapshot) {
              final playlists =
                  dramaSnapshot.data ?? const <FlicksDramaPlaylist>[];
              return Column(
                children: [
                  if (playlists.isNotEmpty) _dramaSuggestionStrip(playlists),
                  _emptyState(
                    'No published posts in this category yet. Please check back later.',
                  ),
                ],
              );
            },
          ),
        );
      }
      return FutureBuilder<List<FlicksDramaPlaylist>>(
        future: _loadHomeDramaSuggestions(),
        builder: (context, dramaSnapshot) {
          final dramaPlaylists =
              dramaSnapshot.data ?? const <FlicksDramaPlaylist>[];
          return FutureBuilder<List<Map<String, dynamic>>>(
            future: _adsFuture,
            builder: (context, adSnapshot) {
              final ads = adSnapshot.data ?? const <Map<String, dynamic>>[];
              final feedItems = <Object>[];
              for (var index = 0; index < filtered.length; index++) {
                feedItems.add(filtered[index]);
                final postNumber = index + 1;
                final dueAds = ads
                    .where((ad) => postNumber % _promotionFrequency(ad) == 0)
                    .toList();
                if (dueAds.isNotEmpty) {
                  feedItems.add(dueAds[(postNumber - 1) % dueAds.length]);
                }
                if (postNumber % 9 == 0 && dramaPlaylists.isNotEmpty) {
                  feedItems.add(dramaPlaylists.first);
                }
              }
              Widget buildFeedItem(int index) {
                final item = feedItems[index];
                if (item is BlogRecord) return _livePostCard(item);
                if (item is FlicksDramaPlaylist) {
                  return _dramaSuggestionStrip(dramaPlaylists);
                }
                return _promotionCard(item as Map<String, dynamic>);
              }

              if (isDesktop) {
                return SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            children: List<Widget>.generate(
                              feedItems.length,
                              buildFeedItem,
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                        SizedBox(width: 290, child: _buildSidebar()),
                      ],
                    ),
                  ),
                );
              }

              return SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => buildFeedItem(index),
                    childCount: feedItems.length,
                  ),
                ),
              );
            },
          );
        },
      );
    },
  );

  Future<List<Map<String, dynamic>>> _loadActiveInFeedAds() async {
    try {
      final adsSettings = await FirebaseFirestore.instance
          .collection('settings')
          .doc('ads')
          .get();
      final settings = adsSettings.data() ?? const <String, dynamic>{};
      if (settings['showAds'] == false ||
          settings['enableInFeedAds'] == false) {
        return [];
      }
      final snapshot = await FirebaseFirestore.instance
          .collection('promotions')
          .where('status', isEqualTo: 'approved')
          .limit(30)
          .get();
      final items = snapshot.docs
          .map((document) => {...document.data(), 'id': document.id})
          .toList();
      return ViyouPromotionHelper.filterApprovedPromotions(
        items,
        type: 'external',
        category: _selectedCategory == 'All' ? null : _selectedCategory,
      );
    } on FirebaseException catch (error) {
      if (error.code != 'permission-denied') rethrow;
      debugPrint('In-feed ads unavailable: ${error.message}');
      return [];
    }
  }

  int _promotionFrequency(Map<String, dynamic> ad) {
    final value = (ad['frequency'] ?? ad['promoFrequency']) as num?;
    final frequency = value?.toInt() ?? 4;
    return frequency.clamp(1, 4);
  }

  Future<Map<String, dynamic>?> _loadActiveBlogAd(String category) async {
    try {
      final settings =
          (await FirebaseFirestore.instance
                  .collection('settings')
                  .doc('ads')
                  .get())
              .data();
      if (settings?['showAds'] == false) return null;
      final snapshot = await FirebaseFirestore.instance
          .collection('promotions')
          .where('status', isEqualTo: 'approved')
          .limit(30)
          .get();
      final items = snapshot.docs.map((doc) => doc.data()).toList();
      final matches = ViyouPromotionHelper.filterApprovedPromotions(
        items,
        type: 'blog_ad',
        category: category,
      );
      return matches.isEmpty ? null : matches.first;
    } on FirebaseException catch (error) {
      if (error.code != 'permission-denied') rethrow;
      debugPrint('Blog ad unavailable: ${error.message}');
      return null;
    }
  }

  Widget _promotionCard(Map<String, dynamic> ad) => Card(
    clipBehavior: Clip.antiAlias,
    color: const Color(0xff1b1724),
    child: InkWell(
      onTap: () {
        final url = ad['targetUrl'];
        if (url is String) _openWebsite(url);
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: AspectRatio(
                      aspectRatio: 16 / 9,
                      child: _promotionMedia(ad),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Icon(
                        Icons.storefront_outlined,
                        color: Color(0xff87ceeb),
                        size: 19,
                      ),
                      const SizedBox(width: 6),
                      const Text(
                        'External Sponsor',
                        style: TextStyle(
                          color: Color(0xff87ceeb),
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'Ad • Every ${_promotionFrequency(ad)} post${_promotionFrequency(ad) == 1 ? '' : 's'}',
                        style: TextStyle(color: Colors.grey[500], fontSize: 11),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '${ad['title'] ?? 'Sponsored'}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Sponsored content',
                    style: TextStyle(color: Colors.grey[400], fontSize: 12),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            const Icon(Icons.open_in_new, size: 20),
          ],
        ),
      ),
    ),
  );

  Widget _promotionMedia(Map<String, dynamic> ad) {
    final media = [ad['mediaData'], ad['image'], ad['imageUrl'], ad['mediaUrl']]
        .whereType<String>()
        .firstWhere((value) => value.trim().isNotEmpty, orElse: () => '');
    if (media.startsWith('data:image/')) {
      final comma = media.indexOf(',');
      if (comma > 0) {
        try {
          return Image.memory(
            base64Decode(media.substring(comma + 1)),
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _promotionPlaceholder(),
          );
        } catch (_) {
          return _promotionPlaceholder();
        }
      }
    }
    if (media.startsWith('http://') || media.startsWith('https://')) {
      return Image.network(
        media,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _promotionPlaceholder(),
      );
    }
    return _promotionPlaceholder();
  }

  Widget _promotionPlaceholder() => const ColoredBox(
    color: Color(0xff2a2035),
    child: Center(
      child: Icon(Icons.campaign_outlined, color: Color(0xfff59e0b)),
    ),
  );

  Widget _buildFlickSuggestions() => FutureBuilder<List<BlogRecord>>(
    future: _flickSuggestionsFuture,
    builder: (context, snapshot) {
      final flicks = snapshot.data ?? const <BlogRecord>[];
      if (flicks.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle(
            'Flicks for you',
            Icons.bolt_rounded,
            const Color(0xffff0050),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 190,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: flicks.length,
              separatorBuilder: (_, __) => const SizedBox(width: 12),
              itemBuilder: (context, index) =>
                  _flickSuggestionCard(flicks[index]),
            ),
          ),
          const SizedBox(height: 22),
        ],
      );
    },
  );

  Widget _dramaSuggestionStrip(List<FlicksDramaPlaylist> playlists) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _sectionTitle(
        'Flicks Drama',
        Icons.video_library_rounded,
        const Color(0xfff59e0b),
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 236,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: playlists.length,
          separatorBuilder: (_, __) => const SizedBox(width: 12),
          itemBuilder: (context, index) =>
              _dramaSuggestionCard(playlists[index]),
        ),
      ),
      const SizedBox(height: 12),
    ],
  );

  Widget _dramaSuggestionCard(FlicksDramaPlaylist playlist) {
    final firstTitle = '${playlist.firstEpisode['title'] ?? 'F-D EP.1'}';
    return GestureDetector(
      onTap: () => _openFlicksDramaPlaylist(playlist, playlists: null),
      child: SizedBox(
        width: 140,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.network(
                      playlist.coverImage,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Image.asset(
                        'assets/viyou_logo.png',
                        fit: BoxFit.cover,
                      ),
                    ),
                    const Positioned(
                      right: 8,
                      bottom: 8,
                      child: Icon(
                        Icons.play_circle_fill_rounded,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 7),
            Text(
              playlist.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            Text(
              firstTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.grey[500], fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openFlicksDramaPlaylist(
    FlicksDramaPlaylist playlist, {
    List<FlicksDramaPlaylist>? playlists,
  }) async {
    final available = playlists ?? await _loadHomeDramaSuggestions();
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ViyouFlicksDramaPage(
          playlists: available,
          initialPlaylistId: playlist.id,
        ),
      ),
    );
  }

  Widget _flickSuggestionCard(BlogRecord flick) {
    final preview = flick.primaryImage;
    return GestureDetector(
      onTap: () => _openFlickInFeed(flick),
      child: SizedBox(
        width: 142,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_isImageSource(preview))
                      _imageSource(preview, fit: BoxFit.cover)
                    else
                      Container(
                        color: const Color(0xff202020),
                        child: const Icon(
                          Icons.bolt_rounded,
                          color: Color(0xffff0050),
                          size: 34,
                        ),
                      ),
                    Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.15),
                            Colors.black.withValues(alpha: 0.7),
                          ],
                        ),
                      ),
                    ),
                    const Positioned(
                      right: 8,
                      bottom: 8,
                      child: Icon(
                        Icons.play_circle_fill_rounded,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              flick.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.1,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openFlickInFeed(BlogRecord flick) async {
    _flicksFuture ??= _loadFlicks();
    final flicks = await _flicksFuture!;
    final index = flicks.indexWhere((item) => item.id == flick.id);
    if (!mounted || index < 0) return;
    setState(() {
      _visitedTabs.add(1);
      _selectedTab = 1;
      _currentFlickIndex = index;
    });
    _MiniPlayerManager.instance.setHidden('flicksTab', true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _flicksPageController.hasClients) {
        _flicksPageController.jumpToPage(index);
      }
    });
  }

  Widget _emptyState(String message) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 42),
    child: Center(
      child: Text(message, style: TextStyle(color: Colors.grey[500])),
    ),
  );

  bool _isImageSource(String? source) =>
      source != null &&
      (source.startsWith('http://') ||
          source.startsWith('https://') ||
          source.startsWith('data:image/'));

  Widget _imageSource(String? source, {BoxFit fit = BoxFit.cover}) {
    if (source == null || source.isEmpty) return _mediaFallback(false);
    if (source.startsWith('data:image/')) {
      final comma = source.indexOf(',');
      if (comma > 0) {
        try {
          return Image.memory(
            base64Decode(source.substring(comma + 1)),
            fit: fit,
            cacheWidth: 512,
            errorBuilder: (_, __, ___) => _mediaFallback(false),
          );
        } catch (_) {
          return _mediaFallback(false);
        }
      }
    }
    return Image.network(
      source,
      fit: fit,
      cacheWidth: 512,
      errorBuilder: (_, __, ___) => _mediaFallback(false),
    );
  }

  String _formatUploadAge(DateTime date) {
    final age = DateTime.now().difference(date);
    if (age.inMinutes < 1) return 'Just now';
    if (age.inHours < 1) return '${age.inMinutes} minutes ago';
    if (age.inDays < 1) return '${age.inHours} hours ago';
    if (age.inDays < 30) return '${age.inDays} days ago';
    if (age.inDays < 365) return '${age.inDays ~/ 30} months ago';
    return '${age.inDays ~/ 365} years ago';
  }

  Future<String?> _compressPromotionScreenshot(XFile file) async {
    final decoded = img.decodeImage(await file.readAsBytes());
    if (decoded == null) return null;
    final resized = decoded.width >= decoded.height
        ? img.copyResize(
            decoded,
            width: decoded.width > 600 ? 600 : decoded.width,
          )
        : img.copyResize(
            decoded,
            height: decoded.height > 600 ? 600 : decoded.height,
          );
    var quality = 80;
    List<int> bytes = img.encodeJpg(resized, quality: quality);
    while (bytes.length > 200000 && quality > 15) {
      quality -= 5;
      bytes = img.encodeJpg(resized, quality: quality);
    }
    if (bytes.length > 200000) return null;
    return 'data:image/jpeg;base64,${base64Encode(bytes)}';
  }

  Widget _promotionQr(String source) {
    if (source.startsWith('data:image/')) {
      try {
        return Image.memory(
          base64Decode(source.substring(source.indexOf(',') + 1)),
          height: 140,
          errorBuilder: (_, __, ___) => const SizedBox.shrink(),
        );
      } on FormatException {
        return const SizedBox.shrink();
      }
    }
    return Image.network(
      source,
      height: 140,
      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
    );
  }

  Future<void> _requestContentPromotion(BlogRecord blog) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showMessage(context, 'Please log in to promote your content.');
      return;
    }
    if (blog.authorUid != user.uid) {
      _showMessage(context, 'You can only promote your own content.');
      return;
    }

    Map<String, dynamic> contentData;
    Map<String, dynamic> promoSettings;
    try {
      final contentSnapshot = await FirebaseFirestore.instance
          .collection('blogs')
          .doc(blog.id)
          .get();
      if (!contentSnapshot.exists) {
        _showMessage(context, 'This content is no longer available.');
        return;
      }
      contentData = contentSnapshot.data()!;
      if (contentData['authorUid'] != user.uid) {
        _showMessage(context, 'You can only promote your own content.');
        return;
      }
      if (contentData['status'] == 'draft') {
        _showMessage(context, 'Only published content can be promoted.');
        return;
      }

      final settingsSnapshot = await FirebaseFirestore.instance
          .collection('settings')
          .doc('promotions')
          .get();
      promoSettings = settingsSnapshot.data() ?? <String, dynamic>{};
    } catch (error) {
      debugPrint('Could not load content promotion details: $error');
      _showMessage(context, 'Could not load promotion details. Please retry.');
      return;
    }

    final rawPricing = promoSettings['pricing'];
    final pricing = rawPricing is Map
        ? Map<String, dynamic>.from(rawPricing)
        : <String, dynamic>{};
    final baseHours = ((pricing['baseHours'] as num?)?.toInt() ?? 50)
        .clamp(1, 1000000)
        .toInt();
    int tierPrice(int tier) {
      final configuredPrice = pricing['tier$tier'];
      if (configuredPrice is num) return configuredPrice.toInt();
      if (tier == 4) return 50;
      if (tier == 3) return 70;
      if (tier == 2) return 80;
      return 100;
    }

    final hoursController = TextEditingController(text: '$baseHours');
    final utrController = TextEditingController();
    var frequency = 4;
    XFile? screenshot;
    String? screenshotData;
    String? errorMessage;
    var isSubmitting = false;

    int calculateTotal() {
      final hours = int.tryParse(hoursController.text) ?? baseHours;
      final multiplier = ((hours < baseHours ? baseHours : hours) / baseHours)
          .ceil();
      return tierPrice(frequency) * multiplier;
    }

    Future<void> submit(
      BuildContext dialogContext,
      StateSetter setDialogState,
    ) async {
      final utr = utrController.text.trim();
      final hours = int.tryParse(hoursController.text);
      if (hours == null || hours < baseHours) {
        setDialogState(() {
          errorMessage = 'Duration must be at least $baseHours hours.';
        });
        return;
      }
      if (utr.length < 5) {
        setDialogState(() {
          errorMessage = 'Enter a valid Transaction ID / UTR.';
        });
        return;
      }

      setDialogState(() {
        isSubmitting = true;
        errorMessage = null;
      });
      try {
        final latestContent = await FirebaseFirestore.instance
            .collection('blogs')
            .doc(blog.id)
            .get();
        if (!latestContent.exists ||
            latestContent.data()?['authorUid'] != user.uid ||
            latestContent.data()?['status'] == 'draft') {
          setDialogState(() {
            isSubmitting = false;
            errorMessage = 'Only your published content can be promoted.';
          });
          return;
        }

        await FirebaseFirestore.instance.collection('promotions').add({
          'uid': user.uid,
          'blogId': blog.id,
          'frequency': frequency,
          'hours': hours,
          'price': calculateTotal(),
          'utr': utr,
          'paymentScreenshot': screenshotData,
          'status': 'pending',
          'timestamp': DateTime.now().toIso8601String(),
        });
        if (dialogContext.mounted) Navigator.of(dialogContext).pop();
        if (mounted) {
          _showMessage(context, 'Promotion request sent for admin review.');
        }
      } catch (error) {
        debugPrint('Content promotion request failed: $error');
        setDialogState(() {
          isSubmitting = false;
          errorMessage = 'Could not submit the request. Please try again.';
        });
      }
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Promote your content'),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    contentData['title']?.toString().trim().isNotEmpty == true
                        ? contentData['title'].toString()
                        : 'Untitled content',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 14),
                  DropdownButtonFormField<int>(
                    value: frequency,
                    decoration: const InputDecoration(
                      labelText: 'Promotion frequency',
                    ),
                    items: [4, 3, 2, 1]
                        .map(
                          (tier) => DropdownMenuItem(
                            value: tier,
                            child: Text(
                              'After every $tier posts — ₹${tierPrice(tier)} / $baseHours hrs',
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: isSubmitting
                        ? null
                        : (value) {
                            if (value == null) return;
                            setDialogState(() {
                              frequency = value;
                            });
                          },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: hoursController,
                    enabled: !isSubmitting,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: 'Duration in hours',
                      helperText: 'Minimum $baseHours hours',
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: utrController,
                    enabled: !isSubmitting,
                    decoration: const InputDecoration(
                      labelText: 'Transaction ID / UTR',
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Pay ₹${calculateTotal()} to ${promoSettings['upiId'] ?? 'himanshusainiaggarwal@okaxis'}',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  if (promoSettings['qrCodeUrl'] is String &&
                      (promoSettings['qrCodeUrl'] as String).isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Center(
                      child: _promotionQr(promoSettings['qrCodeUrl'] as String),
                    ),
                  ],
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: isSubmitting
                        ? null
                        : () async {
                            final picked = await ImagePicker().pickImage(
                              source: ImageSource.gallery,
                            );
                            if (picked == null) return;
                            final compressed =
                                await _compressPromotionScreenshot(picked);
                            setDialogState(() {
                              screenshot = picked;
                              screenshotData = compressed;
                              errorMessage = compressed == null
                                  ? 'Could not compress the payment screenshot.'
                                  : null;
                            });
                          },
                    icon: const Icon(Icons.upload_file_outlined),
                    label: Text(
                      screenshot == null
                          ? 'Attach payment screenshot (optional)'
                          : 'Screenshot: ${screenshot!.name}',
                    ),
                  ),
                  if (errorMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorMessage!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: isSubmitting
                  ? null
                  : () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: isSubmitting
                  ? null
                  : () => submit(dialogContext, setDialogState),
              child: isSubmitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Submit request'),
            ),
          ],
        ),
      ),
    );
    hoursController.dispose();
    utrController.dispose();
  }

  Widget _livePostCard(BlogRecord blog, {bool showPromoteAction = false}) {
    final media = blog.primaryImage;
    final hasImage = _isImageSource(media);
    final hasVideo = blog.video != null || blog.youtubeUrl != null;
    final isLiked = _likedBlogIds.contains(blog.id) || blog.isLiked;
    final likeCount = _likeCounts[blog.id] ?? blog.likesCount;
    final isOwner = blog.authorUid == FirebaseAuth.instance.currentUser?.uid;
    final isPromotionActive =
        blog.isPromoted &&
        blog.promoExpiry != null &&
        blog.promoExpiry!.isAfter(DateTime.now());
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: GestureDetector(
        onTap: () => blog.video != null || blog.youtubeUrl != null
            ? _openVideo(blog)
            : _showBlogDetail(blog),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xff101010),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: .06)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: blog.authorUid == null
                          ? null
                          : () => _openPublicProfile(blog.authorUid!),
                      borderRadius: BorderRadius.circular(24),
                      child: Row(
                        children: [
                          _CreatorAvatar(
                            creatorUid: blog.authorUid,
                            fallbackPhoto: blog.authorPhoto,
                            name: blog.author,
                            radius: 21,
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
                                        blog.author,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    if (blog.authorVerified)
                                      const Padding(
                                        padding: EdgeInsets.only(left: 4),
                                        child: Icon(
                                          Icons.verified_rounded,
                                          color: Color(0xff1da1f2),
                                          size: 15,
                                        ),
                                      ),
                                  ],
                                ),
                                Text(
                                  '${blog.category} • ${_formatUploadAge(blog.date)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.grey[500],
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  _CreatorFollowButton(creatorUid: blog.authorUid),
                  IconButton(
                    onPressed: blog.authorUid == null
                        ? null
                        : () => _openPublicProfile(blog.authorUid!),
                    icon: const Icon(Icons.person_outline_rounded),
                    tooltip: 'Profile',
                  ),
                  IconButton(
                    onPressed: () {},
                    icon: const Icon(Icons.more_horiz_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                blog.title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (hasImage) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: _BlogImageCarousel(images: blog.imageSources),
                ),
              ],
              if (!hasImage && blog.video != null) ...[
                const SizedBox(height: 12),
                _VideoFramePreview(url: blog.video!),
              ],
              if (blog.content.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  blog.content,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey[300], height: 1.4),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  if (hasVideo) ...[
                    const Icon(Icons.visibility_outlined, size: 20),
                    const SizedBox(width: 8),
                    Text(
                      '${blog.viewsCount} views',
                      style: TextStyle(color: Colors.grey[400]),
                    ),
                  ] else ...[
                    IconButton(
                      onPressed: () => _toggleBlogLike(blog),
                      icon: Icon(
                        isLiked
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        color: isLiked ? Colors.redAccent : null,
                        size: 20,
                      ),
                      tooltip: 'Like',
                    ),
                    Text(
                      '$likeCount',
                      style: TextStyle(color: Colors.grey[400]),
                    ),
                  ],
                  const SizedBox(width: 18),
                  const Icon(Icons.mode_comment_outlined, size: 20),
                  const SizedBox(width: 6),
                  Text(
                    '${blog.commentsCount}',
                    style: TextStyle(color: Colors.grey[400]),
                  ),
                  IconButton(
                    onPressed: () => _savePostToPlaylist(blog),
                    icon: const Icon(Icons.playlist_add_rounded, size: 21),
                    tooltip: 'Save to playlist',
                  ),
                  if (showPromoteAction && isOwner)
                    IconButton(
                      onPressed: isPromotionActive
                          ? null
                          : () => _requestContentPromotion(blog),
                      icon: Icon(
                        isPromotionActive
                            ? Icons.check_circle_outline_rounded
                            : Icons.rocket_launch_outlined,
                        size: 20,
                      ),
                      tooltip: isPromotionActive
                          ? 'Promotion active'
                          : 'Promote your content',
                    ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => _copyPostLink(blog),
                    icon: const Icon(Icons.share_outlined, size: 20),
                    tooltip: 'Share',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openPublicProfile(String uid) =>
      _openCreatorProfilePage(context, uid);

  Future<void> _showBlogDetail(BlogRecord blog) async {
    final media = blog.primaryImage;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xff101010),
      builder: (sheetContext) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: .82,
        maxChildSize: .95,
        builder: (_, controller) => FutureBuilder<Map<String, dynamic>?>(
          future: _loadActiveBlogAd(blog.category),
          builder: (context, adSnapshot) {
            final ad = adSnapshot.data;
            return ListView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 30),
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey[700],
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  blog.title,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: blog.authorUid == null
                            ? null
                            : () => _openCreatorProfilePage(
                                context,
                                blog.authorUid,
                              ),
                        borderRadius: BorderRadius.circular(24),
                        child: Row(
                          children: [
                            _CreatorAvatar(
                              creatorUid: blog.authorUid,
                              fallbackPhoto: blog.authorPhoto,
                              name: blog.author,
                              radius: 18,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '${blog.author} • ${blog.category}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: Colors.grey[500]),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    _CreatorFollowButton(creatorUid: blog.authorUid),
                  ],
                ),
                if (_isImageSource(media)) ...[
                  const SizedBox(height: 18),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: _BlogImageCarousel(images: blog.imageSources),
                  ),
                ],
                const SizedBox(height: 18),
                Text(
                  blog.content.isEmpty
                      ? 'No description available.'
                      : blog.content,
                  style: const TextStyle(fontSize: 16, height: 1.55),
                ),
                if (ad != null) ...[
                  const SizedBox(height: 20),
                  _brandSponsoredArticleCard(ad),
                ],
                const SizedBox(height: 24),
                Row(
                  children: [
                    IconButton(
                      onPressed: () => _toggleBlogLike(blog),
                      icon: const Icon(Icons.favorite_border_rounded),
                      tooltip: 'Like',
                    ),
                    const SizedBox(width: 8),
                    Text('${blog.likesCount} likes'),
                    const SizedBox(width: 20),
                    const Icon(Icons.mode_comment_outlined),
                    const SizedBox(width: 8),
                    Text('${blog.commentsCount} comments'),
                  ],
                ),
                const SizedBox(height: 20),
                BlogComments(blog: blog),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _brandSponsoredArticleCard(Map<String, dynamic> ad) => Card(
    color: const Color(0xff1c1b2a),
    child: InkWell(
      onTap: () {
        final url = ad['targetUrl'];
        if (url is String && url.isNotEmpty) _openWebsite(url);
      },
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 92,
                height: 92,
                child: _sponsoredAdImage(ad),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Sponsored',
                    style: TextStyle(
                      color: Color(0xfff59e0b),
                      fontSize: 11,
                      letterSpacing: 1.2,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${ad['title'] ?? 'Brand promotion'}',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${ad['targetCategories'] ?? 'All categories'}',
                    style: TextStyle(color: Colors.grey[400], fontSize: 12),
                  ),
                ],
              ),
            ),
            const Icon(Icons.arrow_outward_rounded),
          ],
        ),
      ),
    ),
  );

  Widget _sponsoredAdImage(Map<String, dynamic> ad) {
    final media = ad['mediaData'];
    if (media is String &&
        (media.startsWith('http://') ||
            media.startsWith('https://') ||
            media.startsWith('data:image/'))) {
      if (media.startsWith('data:image/')) {
        final comma = media.indexOf(',');
        if (comma > 0) {
          return Image.memory(
            base64Decode(media.substring(comma + 1)),
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => const Icon(Icons.campaign_outlined),
          );
        }
      }
      return Image.network(
        media,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => const Icon(Icons.campaign_outlined),
      );
    }
    if (media is String && media.startsWith('data:image/')) {
      final comma = media.indexOf(',');
      if (comma > 0) {
        return Image.memory(
          base64Decode(media.substring(comma + 1)),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const Icon(Icons.campaign_outlined),
        );
      }
    }
    return const ColoredBox(
      color: Color(0xff202020),
      child: Icon(Icons.campaign_outlined, size: 40),
    );
  }

  Future<void> _toggleBlogLike(BlogRecord blog) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showMessage(context, 'Please login to like this post');
      return;
    }
    final liked = _likedBlogIds.contains(blog.id) || blog.isLiked;
    final previousCount = _likeCounts[blog.id] ?? blog.likesCount;
    final nextCount = (previousCount + (liked ? -1 : 1)).clamp(0, 1 << 30);
    if (mounted) {
      setState(() {
        _likeCounts[blog.id] = nextCount;
        if (liked) {
          _likedBlogIds.remove(blog.id);
        } else {
          _likedBlogIds.add(blog.id);
        }
      });
    }
    try {
      await FirebaseFirestore.instance.collection('blogs').doc(blog.id).update({
        'likes': liked
            ? FieldValue.arrayRemove([user.uid])
            : FieldValue.arrayUnion([user.uid]),
      });
      if (mounted) _showMessage(context, liked ? 'Like removed' : 'Post liked');
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _likeCounts[blog.id] = previousCount;
        if (liked) {
          _likedBlogIds.add(blog.id);
        } else {
          _likedBlogIds.remove(blog.id);
        }
      });
      _showMessage(context, 'Like update failed. Please try again.');
    }
  }

  Widget _mediaFallback(bool isFlicker) => AspectRatio(
    aspectRatio: isFlicker ? 9 / 16 : 16 / 9,
    child: Container(
      color: const Color(0xff202020),
      child: const Icon(Icons.image_not_supported_outlined, size: 46),
    ),
  );

  Future<List<List<Map<String, dynamic>>>> _loadStoryGroups() async {
    final now = DateTime.now();
    final currentUser = FirebaseAuth.instance.currentUser;
    final currentUserUid = currentUser?.uid;
    String currentUserName = 'You';
    String? currentUserPhoto;

    if (currentUserUid == null) {
      return const <List<Map<String, dynamic>>>[];
    }

    final userDoc = await FirebaseFirestore.instance
        .collection('users')
        .doc(currentUserUid)
        .get();
    final userData = userDoc.data() ?? const <String, dynamic>{};
    currentUserName =
        '${userData['name'] ?? currentUser?.displayName ?? 'You'}';
    currentUserPhoto = userData['photoURL'] as String? ?? currentUser?.photoURL;
    final following = List<String>.from(
      userData['following'] ?? const <dynamic>[],
    );
    final blockedUsers = <String>{
      ...List<String>.from(userData['blockedUsers'] ?? const <dynamic>[]),
      ...List<String>.from(userData['blockedBy'] ?? const <dynamic>[]),
    };
    final allowedUids = <String>{currentUserUid, ...following};

    final allowedAuthorIds = allowedUids.toList();
    final cutoff = now.subtract(const Duration(hours: 24));
    final storyQueries = <Future<QuerySnapshot<Map<String, dynamic>>>>[];
    for (var start = 0; start < allowedAuthorIds.length; start += 30) {
      final authorBatch = allowedAuthorIds.skip(start).take(30).toList();
      final stories = FirebaseFirestore.instance.collection('stories');
      storyQueries
        ..add(
          stories
              .where('authorUid', whereIn: authorBatch)
              .where('timestamp', isGreaterThan: Timestamp.fromDate(cutoff))
              .orderBy('timestamp', descending: true)
              .limit(100)
              .get(),
        )
        ..add(
          stories
              .where('authorUid', whereIn: authorBatch)
              .where(
                'timestamp',
                isGreaterThanOrEqualTo: cutoff.toUtc().toIso8601String(),
              )
              .orderBy('timestamp', descending: true)
              .limit(100)
              .get(),
        );
    }

    final storySnapshots = await Future.wait(storyQueries);
    final storyDocuments =
        <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};
    for (final snapshot in storySnapshots) {
      for (final document in snapshot.docs) {
        storyDocuments[document.id] = document;
      }
    }
    final recentStories = storyDocuments.values.toList()
      ..sort((a, b) {
        final aTimestamp = a.data()['timestamp'];
        final bTimestamp = b.data()['timestamp'];
        final aTime = aTimestamp is Timestamp
            ? aTimestamp.toDate()
            : DateTime.tryParse('$aTimestamp') ?? DateTime(1970);
        final bTime = bTimestamp is Timestamp
            ? bTimestamp.toDate()
            : DateTime.tryParse('$bTimestamp') ?? DateTime(1970);
        return bTime.compareTo(aTime);
      });
    final authorIds = recentStories
        .map((document) => '${document.data()['authorUid'] ?? ''}')
        .where((uid) => allowedUids.contains(uid))
        .toSet()
        .toList();
    final authorProfiles = <String, Map<String, dynamic>>{};
    for (var start = 0; start < authorIds.length; start += 30) {
      final batchIds = authorIds.skip(start).take(30).toList();
      final authorSnapshot = await FirebaseFirestore.instance
          .collection('users')
          .where(FieldPath.documentId, whereIn: batchIds)
          .get();
      for (final document in authorSnapshot.docs) {
        authorProfiles[document.id] = document.data();
      }
    }

    final groups = <String, List<Map<String, dynamic>>>{};
    for (final doc in recentStories) {
      final data = doc.data();
      final authorUid = '${data['authorUid'] ?? ''}';
      final authorPrivacy = authorProfiles[authorUid] ?? const {};
      final hiddenStoryFrom = List<String>.from(
        authorPrivacy['hiddenStoryFrom'] ?? const <dynamic>[],
      );
      final authorBlockedUsers = List<String>.from(
        authorPrivacy['blockedUsers'] ?? const <dynamic>[],
      );
      if (authorUid.isEmpty ||
          !allowedUids.contains(authorUid) ||
          blockedUsers.contains(authorUid) ||
          hiddenStoryFrom.contains(currentUserUid) ||
          authorBlockedUsers.contains(currentUserUid)) {
        continue;
      }

      final timestampValue = data['timestamp'];
      DateTime? timestamp;
      if (timestampValue is Timestamp) {
        timestamp = timestampValue.toDate();
      } else if (timestampValue is String) {
        timestamp = DateTime.tryParse(timestampValue);
      }
      if (timestamp == null) continue;
      if (now.difference(timestamp).inHours > 24) continue;

      groups.putIfAbsent(authorUid, () => <Map<String, dynamic>>[]).add({
        'id': doc.id,
        ...data,
      });
    }

    final orderedGroups = groups.values.toList();
    for (final group in orderedGroups) {
      group.sort((a, b) {
        final aTime = a['timestamp'] is Timestamp
            ? (a['timestamp'] as Timestamp).toDate()
            : DateTime.tryParse('${a['timestamp'] ?? ''}') ?? DateTime(1970);
        final bTime = b['timestamp'] is Timestamp
            ? (b['timestamp'] as Timestamp).toDate()
            : DateTime.tryParse('${b['timestamp'] ?? ''}') ?? DateTime(1970);
        return bTime.compareTo(aTime);
      });
    }

    orderedGroups.sort((a, b) {
      final aTime = a.first['timestamp'] is Timestamp
          ? (a.first['timestamp'] as Timestamp).toDate()
          : DateTime.tryParse('${a.first['timestamp'] ?? ''}') ??
                DateTime(1970);
      final bTime = b.first['timestamp'] is Timestamp
          ? (b.first['timestamp'] as Timestamp).toDate()
          : DateTime.tryParse('${b.first['timestamp'] ?? ''}') ??
                DateTime(1970);
      return bTime.compareTo(aTime);
    });

    final ownerGroup = groups[currentUserUid];
    final otherGroups = orderedGroups
        .where((group) => '${group.first['authorUid'] ?? ''}' != currentUserUid)
        .toList();

    if (ownerGroup != null) {
      final ownerList = [...ownerGroup];
      ownerList.sort((a, b) {
        final aTime = a['timestamp'] is Timestamp
            ? (a['timestamp'] as Timestamp).toDate()
            : DateTime.tryParse('${a['timestamp'] ?? ''}') ?? DateTime(1970);
        final bTime = b['timestamp'] is Timestamp
            ? (b['timestamp'] as Timestamp).toDate()
            : DateTime.tryParse('${b['timestamp'] ?? ''}') ?? DateTime(1970);
        return bTime.compareTo(aTime);
      });
      return [ownerList, ...otherGroups];
    }

    return [
      [
        {
          'id': 'owner-placeholder',
          'authorUid': currentUserUid,
          'authorName': currentUserName,
          'authorPhoto': currentUserPhoto,
          'status': 'empty',
          'timestamp': Timestamp.fromDate(now),
          'statusMessage': '',
          'storyText': '',
        },
      ],
      ...otherGroups,
    ];
  }

  bool _isStorySeenByCurrentUser(Map<String, dynamic> story) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return false;
    final seenBy = story['seenBy'];
    final viewedByUids = story['viewedByUids'];
    return (seenBy is List && seenBy.contains(uid)) ||
        (viewedByUids is List && viewedByUids.contains(uid));
  }

  Future<void> _markStoryAsSeen(String storyId) async {
    try {
      await _recordStoryView(storyId);
    } catch (error) {
      debugPrint('Could not record story view: $error');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not update story view')),
        );
      }
    }
  }

  Future<void> _showCreateStorySheet() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      await _showAuthDialog();
      return;
    }

    final userDoc = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final userData = userDoc.data() ?? const <String, dynamic>{};
    final authorName = userData['name'] ?? user.displayName ?? 'Creator';
    final authorPhoto = userData['photoURL'] ?? user.photoURL;

    final picker = ImagePicker();
    final result = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff121212),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                'Create story',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.text_fields_rounded),
              title: const Text('Text story'),
              onTap: () => Navigator.pop(sheetContext, 'text'),
            ),
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: const Text('Photo story'),
              onTap: () => Navigator.pop(sheetContext, 'image'),
            ),
            ListTile(
              leading: const Icon(Icons.videocam_outlined),
              title: const Text('Video story'),
              onTap: () => Navigator.pop(sheetContext, 'video'),
            ),
          ],
        ),
      ),
    );

    if (result == null) return;

    String? mediaUrl;
    String? storyDrawingUrl;
    String? storyText;
    int storyBackgroundColor = const Color(0xff1f2937).value;
    int storyTextColor = 0xffffffff;
    double storyTextSize = 22;
    String storyImageFilter = 'none';
    List<Map<String, dynamic>> textStickers = <Map<String, dynamic>>[];
    final List<Color> palette = [
      const Color(0xff1f2937),
      const Color(0xff111827),
      const Color(0xff7c3aed),
      const Color(0xff0f766e),
      const Color(0xfff59e0b),
      const Color(0xffef4444),
      const Color(0xff2563eb),
      const Color(0xffdb2777),
      const Color(0xffffffff),
      const Color(0xfffacc15),
    ];
    final List<String> emojiList = const ['✨', '❤️', '🎉', '🔥', '🌟', '🚀'];

    try {
      if (result == 'text') {
        final textResult = await showDialog<Map<String, dynamic>>(
          context: context,
          builder: (dialogContext) {
            final controller = TextEditingController();
            Color selectedColor = const Color(0xff1f2937);
            Color selectedTextColor = const Color(0xffffffff);
            String selectedFont = 'Bold';
            String selectedEffect = 'Glow';
            double fontSize = 30;
            String activeTool = 'text';

            return Dialog.fullscreen(
              child: StatefulBuilder(
                builder: (context, setState) {
                  return Scaffold(
                    backgroundColor: selectedColor,
                    body: SafeArea(
                      child: Row(
                        children: [
                          Container(
                            width: 110,
                            padding: const EdgeInsets.symmetric(vertical: 18),
                            color: Colors.black.withValues(alpha: 0.2),
                            child: Column(
                              children: [
                                IconButton(
                                  onPressed: () => Navigator.pop(dialogContext),
                                  icon: const Icon(
                                    Icons.close,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                _storyToolButton(
                                  icon: Icons.text_fields_rounded,
                                  label: 'Aa',
                                  active: activeTool == 'text',
                                  onTap: () =>
                                      setState(() => activeTool = 'text'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.emoji_emotions_outlined,
                                  label: '😊',
                                  active: activeTool == 'emoji',
                                  onTap: () =>
                                      setState(() => activeTool = 'emoji'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.palette_outlined,
                                  label: '🎨',
                                  active: activeTool == 'style',
                                  onTap: () =>
                                      setState(() => activeTool = 'style'),
                                ),
                                const Spacer(),
                                FilledButton(
                                  onPressed: () {
                                    final value = controller.text.trim();
                                    if (value.isEmpty) return;
                                    Navigator.pop(dialogContext, {
                                      'text': value,
                                      'backgroundColor': selectedColor.value,
                                      'textColor': selectedTextColor.value,
                                      'fontSize': fontSize,
                                      'fontStyle': selectedFont,
                                      'effect': selectedEffect,
                                    });
                                  },
                                  child: const Text('Post'),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Column(
                              children: [
                                Expanded(
                                  child: Container(
                                    alignment: Alignment.center,
                                    padding: const EdgeInsets.all(18),
                                    child: Text(
                                      controller.text.trim().isEmpty
                                          ? 'Tap on the left to add text'
                                          : controller.text.trim(),
                                      textAlign: TextAlign.center,
                                      maxLines: 12,
                                      style: TextStyle(
                                        color: selectedTextColor,
                                        fontSize: fontSize,
                                        fontWeight: selectedFont == 'Bold'
                                            ? FontWeight.w800
                                            : (selectedFont == 'Italic'
                                                  ? FontWeight.w500
                                                  : FontWeight.w700),
                                        fontStyle: selectedFont == 'Italic'
                                            ? FontStyle.italic
                                            : FontStyle.normal,
                                        letterSpacing: selectedFont == 'Classic'
                                            ? 0.4
                                            : 0.0,
                                        shadows: selectedEffect == 'Glow'
                                            ? const [
                                                Shadow(
                                                  color: Colors.black38,
                                                  blurRadius: 18,
                                                  offset: Offset(0, 2),
                                                ),
                                              ]
                                            : null,
                                      ),
                                    ),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.fromLTRB(
                                    12,
                                    10,
                                    12,
                                    14,
                                  ),
                                  color: Colors.black.withValues(alpha: 0.18),
                                  child: Column(
                                    children: [
                                      if (activeTool == 'text')
                                        TextField(
                                          controller: controller,
                                          maxLines: 5,
                                          textAlign: TextAlign.center,
                                          onChanged: (_) => setState(() {}),
                                          style: TextStyle(
                                            color: selectedTextColor,
                                            fontSize: fontSize,
                                            fontWeight: FontWeight.w700,
                                          ),
                                          decoration: InputDecoration(
                                            filled: true,
                                            fillColor: Colors.black.withValues(
                                              alpha: 0.18,
                                            ),
                                            hintText: 'Write your story',
                                            hintStyle: TextStyle(
                                              color: selectedTextColor
                                                  .withValues(alpha: 0.7),
                                            ),
                                            border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(16),
                                              borderSide: BorderSide.none,
                                            ),
                                          ),
                                        ),
                                      if (activeTool == 'emoji')
                                        Wrap(
                                          spacing: 10,
                                          runSpacing: 10,
                                          children: emojiList.map((emoji) {
                                            return GestureDetector(
                                              onTap: () {
                                                final value = controller.text
                                                    .trim();
                                                controller.text = value.isEmpty
                                                    ? emoji
                                                    : '$value $emoji';
                                                controller.selection =
                                                    TextSelection.fromPosition(
                                                      TextPosition(
                                                        offset: controller
                                                            .text
                                                            .length,
                                                      ),
                                                    );
                                                setState(() {});
                                              },
                                              child: Text(
                                                emoji,
                                                style: const TextStyle(
                                                  fontSize: 28,
                                                ),
                                              ),
                                            );
                                          }).toList(),
                                        ),
                                      if (activeTool == 'style')
                                        Column(
                                          children: [
                                            Row(
                                              children: [
                                                const Text('Style'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: SingleChildScrollView(
                                                    scrollDirection:
                                                        Axis.horizontal,
                                                    child: Row(
                                                      children:
                                                          [
                                                            'Classic',
                                                            'Bold',
                                                            'Italic',
                                                          ].map((style) {
                                                            final active =
                                                                selectedFont ==
                                                                style;
                                                            return Padding(
                                                              padding:
                                                                  const EdgeInsets.only(
                                                                    right: 8,
                                                                  ),
                                                              child: ChoiceChip(
                                                                label: Text(
                                                                  style,
                                                                ),
                                                                selected:
                                                                    active,
                                                                onSelected: (_) =>
                                                                    setState(
                                                                      () => selectedFont =
                                                                          style,
                                                                    ),
                                                                selectedColor:
                                                                    const Color(
                                                                      0xfff59e0b,
                                                                    ),
                                                              ),
                                                            );
                                                          }).toList(),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Effect'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: SingleChildScrollView(
                                                    scrollDirection:
                                                        Axis.horizontal,
                                                    child: Row(
                                                      children:
                                                          [
                                                            'Glow',
                                                            'Bounce',
                                                            'None',
                                                          ].map((effect) {
                                                            final active =
                                                                selectedEffect ==
                                                                effect;
                                                            return Padding(
                                                              padding:
                                                                  const EdgeInsets.only(
                                                                    right: 8,
                                                                  ),
                                                              child: ChoiceChip(
                                                                label: Text(
                                                                  effect,
                                                                ),
                                                                selected:
                                                                    active,
                                                                onSelected: (_) =>
                                                                    setState(
                                                                      () => selectedEffect =
                                                                          effect,
                                                                    ),
                                                                selectedColor:
                                                                    const Color(
                                                                      0xff8b5cf6,
                                                                    ),
                                                              ),
                                                            );
                                                          }).toList(),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Size'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Slider(
                                                    min: 18,
                                                    max: 48,
                                                    value: fontSize,
                                                    activeColor: const Color(
                                                      0xfff59e0b,
                                                    ),
                                                    onChanged: (value) =>
                                                        setState(
                                                          () =>
                                                              fontSize = value,
                                                        ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Text color'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Wrap(
                                                    spacing: 8,
                                                    runSpacing: 8,
                                                    children: palette.map((
                                                      color,
                                                    ) {
                                                      final active =
                                                          selectedTextColor ==
                                                          color;
                                                      return GestureDetector(
                                                        onTap: () => setState(
                                                          () =>
                                                              selectedTextColor =
                                                                  color,
                                                        ),
                                                        child: Container(
                                                          width: 28,
                                                          height: 28,
                                                          decoration: BoxDecoration(
                                                            color: color,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  8,
                                                                ),
                                                            border: Border.all(
                                                              color: active
                                                                  ? Colors.white
                                                                  : Colors
                                                                        .transparent,
                                                              width: 2,
                                                            ),
                                                          ),
                                                        ),
                                                      );
                                                    }).toList(),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Background'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Wrap(
                                                    spacing: 8,
                                                    runSpacing: 8,
                                                    children: palette.map((
                                                      color,
                                                    ) {
                                                      final active =
                                                          selectedColor ==
                                                          color;
                                                      return GestureDetector(
                                                        onTap: () => setState(
                                                          () => selectedColor =
                                                              color,
                                                        ),
                                                        child: Container(
                                                          width: 28,
                                                          height: 28,
                                                          decoration: BoxDecoration(
                                                            color: color,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  8,
                                                                ),
                                                            border: Border.all(
                                                              color: active
                                                                  ? Colors.white
                                                                  : Colors
                                                                        .transparent,
                                                              width: 2,
                                                            ),
                                                          ),
                                                        ),
                                                      );
                                                    }).toList(),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            );
          },
        );
        if (textResult == null) return;
        storyText = textResult['text'] as String?;
        storyBackgroundColor =
            (textResult['backgroundColor'] as int?) ??
            const Color(0xff1f2937).value;
        storyTextColor = (textResult['textColor'] as int?) ?? 0xffffffff;
        storyTextSize = (textResult['fontSize'] as num?)?.toDouble() ?? 22;
        if (storyText == null || storyText.isEmpty) return;
      } else {
        XFile? media;
        if (result == 'image') {
          media = await _pickImageWithCameraChoice(
            context,
            purpose: 'capture a story photo',
          );
        } else {
          final source = await showModalBottomSheet<ImageSource>(
            context: context,
            backgroundColor: const Color(0xff171717),
            builder: (sheetContext) => SafeArea(
              child: Wrap(
                children: [
                  ListTile(
                    leading: const Icon(Icons.videocam_outlined),
                    title: const Text('Record video'),
                    onTap: () async {
                      Navigator.pop(sheetContext, ImageSource.camera);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.video_library_outlined),
                    title: const Text('Choose from gallery'),
                    onTap: () async {
                      Navigator.pop(sheetContext, ImageSource.gallery);
                    },
                  ),
                ],
              ),
            ),
          );
          if (source != null) {
            media = await picker.pickVideo(source: source);
          }
        }
        if (media == null) return;

        final mediaBytes = await media.readAsBytes();

        final editorResult = await showDialog<Map<String, dynamic>>(
          context: context,
          builder: (previewContext) {
            final canvasKey = GlobalKey();
            final textController = TextEditingController();
            List<Map<String, dynamic>> stickers = <Map<String, dynamic>>[];
            Color selectedColor = const Color(0xff101827);
            Color selectedTextColor = const Color(0xffffffff);
            String selectedFont = 'Bold';
            String selectedEffect = 'Glow';
            String selectedFilter = 'none';
            double fontSize = 30;
            String activeTool = 'text';
            int selectedStickerIndex = -1;
            final strokes = <_StoryStroke>[];
            _StoryStroke? activeStroke;

            void addDrawingPoint(Offset localPosition, StateSetter redraw) {
              final box =
                  canvasKey.currentContext?.findRenderObject() as RenderBox?;
              if (box == null || box.size.isEmpty) return;
              activeStroke?.points.add(
                Offset(
                  (localPosition.dx / box.size.width).clamp(0.0, 1.0),
                  (localPosition.dy / box.size.height).clamp(0.0, 1.0),
                ),
              );
              redraw(() {});
            }

            Future<Uint8List?> renderDrawing() async {
              if (strokes.isEmpty) return null;
              final box =
                  canvasKey.currentContext?.findRenderObject() as RenderBox?;
              if (box == null || box.size.isEmpty) return null;
              final recorder = ui.PictureRecorder();
              final canvas = ui.Canvas(recorder);
              canvas.scale(720 / box.size.width, 1280 / box.size.height);
              _StoryDrawingPainter(strokes).paint(canvas, box.size);
              final image = await recorder.endRecording().toImage(720, 1280);
              final data = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              image.dispose();
              return data?.buffer.asUint8List();
            }

            Future<void> showPreview() async {
              final drawingBytes = await renderDrawing();
              final preview = await showDialog<Map<String, dynamic>>(
                context: context,
                builder: (_) => AlertDialog(
                  backgroundColor: const Color(0xff111827),
                  title: const Text('Preview story'),
                  content: SizedBox(
                    width: 280,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 220,
                          height: 360,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(20),
                            color: selectedColor,
                          ),
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: result == 'image'
                                    ? ColorFiltered(
                                        colorFilter:
                                            _storyImageFilter(selectedFilter) ??
                                            const ColorFilter.mode(
                                              Colors.transparent,
                                              BlendMode.dst,
                                            ),
                                        child: Image.memory(
                                          mediaBytes,
                                          fit: BoxFit.cover,
                                        ),
                                      )
                                    : Container(
                                        color: const Color(0xff111827),
                                        child: const Center(
                                          child: Icon(
                                            Icons.videocam_outlined,
                                            size: 64,
                                            color: Colors.white70,
                                          ),
                                        ),
                                      ),
                              ),
                              if (strokes.isNotEmpty)
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: CustomPaint(
                                      painter: _StoryDrawingPainter(strokes),
                                    ),
                                  ),
                                ),
                              ...stickers.asMap().entries.map((entry) {
                                final sticker = entry.value;
                                final color = Color(sticker['color'] as int);
                                final scale =
                                    (sticker['scale'] as num?)?.toDouble() ??
                                    1.0;
                                final style = sticker['fontStyle'] as String;
                                final effect = sticker['effect'] as String;
                                final text = sticker['text'] as String;
                                return Positioned(
                                  left: (sticker['x'] as double) * 170,
                                  top: (sticker['y'] as double) * 250,
                                  child: Transform.scale(
                                    scale: scale,
                                    child: Text(
                                      text,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: color,
                                        fontSize: (sticker['fontSize'] as num)
                                            .toDouble(),
                                        fontWeight: style == 'Bold'
                                            ? FontWeight.w800
                                            : (style == 'Italic'
                                                  ? FontWeight.w500
                                                  : FontWeight.w700),
                                        fontStyle: style == 'Italic'
                                            ? FontStyle.italic
                                            : FontStyle.normal,
                                        shadows: effect == 'Glow'
                                            ? const [
                                                Shadow(
                                                  color: Colors.black38,
                                                  blurRadius: 14,
                                                  offset: Offset(0, 2),
                                                ),
                                              ]
                                            : null,
                                      ),
                                    ),
                                  ),
                                );
                              }),
                            ],
                          ),
                        ),
                        if (stickers.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              stickers
                                  .map((item) => item['text'] as String)
                                  .join('\n'),
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, null),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(context, {
                        'text': stickers
                            .map((item) => item['text'] as String)
                            .join('\n'),
                        'backgroundColor': selectedColor.value,
                        'textColor': selectedTextColor.value,
                        'fontSize': fontSize,
                        'mediaBytes': mediaBytes,
                        'storyStickers': stickers,
                        'imageFilter': selectedFilter,
                        'drawingBytes': drawingBytes,
                      }),
                      child: const Text('Publish'),
                    ),
                  ],
                ),
              );
              if (preview == null) return;
              Navigator.pop(previewContext, preview);
            }

            return Dialog.fullscreen(
              child: StatefulBuilder(
                builder: (context, setState) {
                  void addSticker(String text, {bool isEmoji = false}) {
                    final box =
                        canvasKey.currentContext?.findRenderObject()
                            as RenderBox?;
                    final size = box?.size ?? const Size(300, 500);
                    final x = size.width > 0 ? 0.5 : 0.5;
                    final y = size.height > 0 ? 0.5 : 0.5;
                    stickers.add({
                      'text': text,
                      'x': x,
                      'y': y,
                      'color': selectedTextColor.value,
                      'fontSize': fontSize,
                      'fontStyle': selectedFont,
                      'effect': selectedEffect,
                      'emoji': isEmoji,
                      'align': 'center',
                      'scale': 1.0,
                    });
                    selectedStickerIndex = stickers.length - 1;
                    setState(() {});
                  }

                  void addStickerAtPoint(Offset localPosition) {
                    final box =
                        canvasKey.currentContext?.findRenderObject()
                            as RenderBox?;
                    if (box == null) return;
                    final size = box.size;
                    final dx = (localPosition.dx / size.width).clamp(0.0, 1.0);
                    final dy = (localPosition.dy / size.height).clamp(0.0, 1.0);
                    stickers.add({
                      'text': activeTool == 'emoji' ? '✨' : 'Add text',
                      'x': dx,
                      'y': dy,
                      'color': selectedTextColor.value,
                      'fontSize': fontSize,
                      'fontStyle': selectedFont,
                      'effect': selectedEffect,
                      'emoji': activeTool == 'emoji',
                      'align': 'center',
                      'scale': 1.0,
                    });
                    selectedStickerIndex = stickers.length - 1;
                    setState(() {});
                  }

                  return Scaffold(
                    backgroundColor: selectedColor,
                    body: SafeArea(
                      child: Row(
                        children: [
                          Container(
                            width: 110,
                            padding: const EdgeInsets.symmetric(vertical: 18),
                            color: Colors.black.withValues(alpha: 0.2),
                            child: Column(
                              children: [
                                IconButton(
                                  onPressed: () =>
                                      Navigator.pop(previewContext),
                                  icon: const Icon(
                                    Icons.close,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                _storyToolButton(
                                  icon: Icons.text_fields_rounded,
                                  label: 'Aa',
                                  active: activeTool == 'text',
                                  onTap: () =>
                                      setState(() => activeTool = 'text'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.emoji_emotions_outlined,
                                  label: '😊',
                                  active: activeTool == 'emoji',
                                  onTap: () =>
                                      setState(() => activeTool = 'emoji'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.palette_outlined,
                                  label: '🎨',
                                  active: activeTool == 'style',
                                  onTap: () =>
                                      setState(() => activeTool = 'style'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.filter_vintage_outlined,
                                  label: 'Filter',
                                  active: activeTool == 'filter',
                                  onTap: () =>
                                      setState(() => activeTool = 'filter'),
                                ),
                                const SizedBox(height: 10),
                                _storyToolButton(
                                  icon: Icons.draw_outlined,
                                  label: 'Draw',
                                  active: activeTool == 'draw',
                                  onTap: () =>
                                      setState(() => activeTool = 'draw'),
                                ),
                                const Spacer(),
                                FilledButton(
                                  onPressed: showPreview,
                                  child: const Text('Post'),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Column(
                              children: [
                                Expanded(
                                  child: Stack(
                                    key: canvasKey,
                                    children: [
                                      Positioned.fill(
                                        child: result == 'image'
                                            ? ColorFiltered(
                                                colorFilter:
                                                    _storyImageFilter(
                                                      selectedFilter,
                                                    ) ??
                                                    const ColorFilter.mode(
                                                      Colors.transparent,
                                                      BlendMode.dst,
                                                    ),
                                                child: Image.memory(
                                                  mediaBytes,
                                                  fit: BoxFit.cover,
                                                ),
                                              )
                                            : Container(
                                                color: const Color(0xff111827),
                                                child: const Center(
                                                  child: Icon(
                                                    Icons.videocam_outlined,
                                                    size: 64,
                                                    color: Colors.white70,
                                                  ),
                                                ),
                                              ),
                                      ),
                                      Positioned.fill(
                                        child: GestureDetector(
                                          onTapDown: (details) {
                                            if (activeTool == 'text' ||
                                                activeTool == 'emoji') {
                                              addStickerAtPoint(
                                                details.localPosition,
                                              );
                                            }
                                          },
                                          onPanStart: activeTool == 'draw'
                                              ? (details) {
                                                  activeStroke = _StoryStroke(
                                                    points: [],
                                                    color: selectedTextColor,
                                                  );
                                                  strokes.add(activeStroke!);
                                                  addDrawingPoint(
                                                    details.localPosition,
                                                    setState,
                                                  );
                                                }
                                              : null,
                                          onPanUpdate: activeTool == 'draw'
                                              ? (details) => addDrawingPoint(
                                                  details.localPosition,
                                                  setState,
                                                )
                                              : null,
                                          onPanEnd: activeTool == 'draw'
                                              ? (_) => activeStroke = null
                                              : null,
                                          child: Stack(
                                            children: [
                                              if (strokes.isNotEmpty)
                                                Positioned.fill(
                                                  child: IgnorePointer(
                                                    child: CustomPaint(
                                                      painter:
                                                          _StoryDrawingPainter(
                                                            strokes,
                                                          ),
                                                    ),
                                                  ),
                                                ),
                                              ...stickers.asMap().entries.map((
                                                entry,
                                              ) {
                                                final index = entry.key;
                                                final sticker = entry.value;
                                                final isSelected =
                                                    index ==
                                                    selectedStickerIndex;
                                                final left =
                                                    (sticker['x'] as double) *
                                                    (MediaQuery.of(
                                                          context,
                                                        ).size.width -
                                                        120);
                                                final top =
                                                    (sticker['y'] as double) *
                                                    (MediaQuery.of(
                                                          context,
                                                        ).size.height -
                                                        180);
                                                final text =
                                                    sticker['text'] as String;
                                                final style =
                                                    sticker['fontStyle']
                                                        as String;
                                                final effect =
                                                    sticker['effect'] as String;
                                                final stickerFontSize =
                                                    (sticker['fontSize'] as num)
                                                        .toDouble();
                                                final scale =
                                                    (sticker['scale'] as num?)
                                                        ?.toDouble() ??
                                                    1.0;
                                                final color = Color(
                                                  sticker['color'] as int,
                                                );
                                                final isEmoji =
                                                    sticker['emoji'] == true;

                                                return Positioned(
                                                  left: left,
                                                  top: top,
                                                  child: GestureDetector(
                                                    onTap: () => setState(
                                                      () =>
                                                          selectedStickerIndex =
                                                              index,
                                                    ),
                                                    onPanUpdate: (event) {
                                                      final rect =
                                                          context.findRenderObject()
                                                              as RenderBox?;
                                                      if (rect == null) return;
                                                      final size = rect.size;
                                                      final dx =
                                                          ((left +
                                                                      event
                                                                          .delta
                                                                          .dx) /
                                                                  size.width)
                                                              .clamp(0.0, 1.0);
                                                      final dy =
                                                          ((top +
                                                                      event
                                                                          .delta
                                                                          .dy) /
                                                                  size.height)
                                                              .clamp(0.0, 1.0);
                                                      stickers[index]['x'] = dx;
                                                      stickers[index]['y'] = dy;
                                                      setState(() {});
                                                    },
                                                    child: Transform.scale(
                                                      scale: scale,
                                                      child: Container(
                                                        padding:
                                                            const EdgeInsets.all(
                                                              6,
                                                            ),
                                                        decoration: isSelected
                                                            ? BoxDecoration(
                                                                border: Border.all(
                                                                  color: Colors
                                                                      .white,
                                                                  width: 2,
                                                                ),
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                      10,
                                                                    ),
                                                              )
                                                            : null,
                                                        child: Text(
                                                          text,
                                                          textAlign:
                                                              TextAlign.center,
                                                          style: TextStyle(
                                                            color: color,
                                                            fontSize:
                                                                stickerFontSize,
                                                            fontWeight:
                                                                style == 'Bold'
                                                                ? FontWeight
                                                                      .w800
                                                                : (style ==
                                                                          'Italic'
                                                                      ? FontWeight
                                                                            .w500
                                                                      : FontWeight
                                                                            .w700),
                                                            fontStyle:
                                                                style ==
                                                                    'Italic'
                                                                ? FontStyle
                                                                      .italic
                                                                : FontStyle
                                                                      .normal,
                                                            letterSpacing:
                                                                isEmoji
                                                                ? 0
                                                                : 0.5,
                                                            shadows:
                                                                effect == 'Glow'
                                                                ? const [
                                                                    Shadow(
                                                                      color: Colors
                                                                          .black38,
                                                                      blurRadius:
                                                                          16,
                                                                      offset:
                                                                          Offset(
                                                                            0,
                                                                            2,
                                                                          ),
                                                                    ),
                                                                  ]
                                                                : null,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              }),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.fromLTRB(
                                    12,
                                    10,
                                    12,
                                    14,
                                  ),
                                  color: Colors.black.withValues(alpha: 0.18),
                                  child: Column(
                                    children: [
                                      if (selectedStickerIndex >= 0) ...[
                                        Row(
                                          children: [
                                            const Text('Align'),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: Row(
                                                children: [
                                                  _storyAlignButton(
                                                    'Left',
                                                    Icons.format_align_left,
                                                    () {
                                                      stickers[selectedStickerIndex]['align'] =
                                                          'left';
                                                      setState(() {});
                                                    },
                                                  ),
                                                  _storyAlignButton(
                                                    'Center',
                                                    Icons.format_align_center,
                                                    () {
                                                      stickers[selectedStickerIndex]['align'] =
                                                          'center';
                                                      setState(() {});
                                                    },
                                                  ),
                                                  _storyAlignButton(
                                                    'Right',
                                                    Icons.format_align_right,
                                                    () {
                                                      stickers[selectedStickerIndex]['align'] =
                                                          'right';
                                                      setState(() {});
                                                    },
                                                  ),
                                                ],
                                              ),
                                            ),
                                            IconButton(
                                              onPressed: () {
                                                stickers.removeAt(
                                                  selectedStickerIndex,
                                                );
                                                selectedStickerIndex = -1;
                                                setState(() {});
                                              },
                                              icon: const Icon(
                                                Icons.delete_outline_rounded,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                        Row(
                                          children: [
                                            const Text('Resize'),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: Slider(
                                                min: 0.6,
                                                max: 1.8,
                                                value:
                                                    ((stickers[selectedStickerIndex]['scale']
                                                                as num?) ??
                                                            1.0)
                                                        .toDouble(),
                                                activeColor: const Color(
                                                  0xfff59e0b,
                                                ),
                                                onChanged: (value) {
                                                  stickers[selectedStickerIndex]['scale'] =
                                                      value;
                                                  setState(() {});
                                                },
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                      ],
                                      if (activeTool == 'text')
                                        TextField(
                                          controller: textController,
                                          decoration: InputDecoration(
                                            hintText: 'Type text on the story',
                                            filled: true,
                                            fillColor: Colors.black.withValues(
                                              alpha: 0.18,
                                            ),
                                            border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(14),
                                              borderSide: BorderSide.none,
                                            ),
                                          ),
                                          onSubmitted: (value) {
                                            if (value.trim().isEmpty) return;
                                            addSticker(value.trim());
                                            textController.clear();
                                          },
                                        ),
                                      if (activeTool == 'emoji')
                                        Wrap(
                                          spacing: 10,
                                          runSpacing: 10,
                                          children: emojiList.map((emoji) {
                                            return GestureDetector(
                                              onTap: () => addSticker(
                                                emoji,
                                                isEmoji: true,
                                              ),
                                              child: Text(
                                                emoji,
                                                style: const TextStyle(
                                                  fontSize: 28,
                                                ),
                                              ),
                                            );
                                          }).toList(),
                                        ),
                                      if (activeTool == 'style')
                                        Column(
                                          children: [
                                            Row(
                                              children: [
                                                const Text('Style'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: SingleChildScrollView(
                                                    scrollDirection:
                                                        Axis.horizontal,
                                                    child: Row(
                                                      children:
                                                          [
                                                            'Classic',
                                                            'Bold',
                                                            'Italic',
                                                          ].map((style) {
                                                            final active =
                                                                selectedFont ==
                                                                style;
                                                            return Padding(
                                                              padding:
                                                                  const EdgeInsets.only(
                                                                    right: 8,
                                                                  ),
                                                              child: ChoiceChip(
                                                                label: Text(
                                                                  style,
                                                                ),
                                                                selected:
                                                                    active,
                                                                onSelected: (_) =>
                                                                    setState(
                                                                      () => selectedFont =
                                                                          style,
                                                                    ),
                                                                selectedColor:
                                                                    const Color(
                                                                      0xfff59e0b,
                                                                    ),
                                                              ),
                                                            );
                                                          }).toList(),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Text color'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Wrap(
                                                    spacing: 8,
                                                    runSpacing: 8,
                                                    children: palette.map((
                                                      color,
                                                    ) {
                                                      final active =
                                                          selectedTextColor ==
                                                          color;
                                                      return GestureDetector(
                                                        onTap: () => setState(
                                                          () =>
                                                              selectedTextColor =
                                                                  color,
                                                        ),
                                                        child: Container(
                                                          width: 28,
                                                          height: 28,
                                                          decoration: BoxDecoration(
                                                            color: color,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  8,
                                                                ),
                                                            border: Border.all(
                                                              color: active
                                                                  ? Colors.white
                                                                  : Colors
                                                                        .transparent,
                                                              width: 2,
                                                            ),
                                                          ),
                                                        ),
                                                      );
                                                    }).toList(),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Size'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Slider(
                                                    min: 18,
                                                    max: 54,
                                                    value: fontSize,
                                                    activeColor: const Color(
                                                      0xfff59e0b,
                                                    ),
                                                    onChanged: (value) =>
                                                        setState(
                                                          () =>
                                                              fontSize = value,
                                                        ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                const Text('Effect'),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: SingleChildScrollView(
                                                    scrollDirection:
                                                        Axis.horizontal,
                                                    child: Row(
                                                      children:
                                                          [
                                                            'Glow',
                                                            'Bounce',
                                                            'None',
                                                          ].map((effect) {
                                                            final active =
                                                                selectedEffect ==
                                                                effect;
                                                            return Padding(
                                                              padding:
                                                                  const EdgeInsets.only(
                                                                    right: 8,
                                                                  ),
                                                              child: ChoiceChip(
                                                                label: Text(
                                                                  effect,
                                                                ),
                                                                selected:
                                                                    active,
                                                                onSelected: (_) =>
                                                                    setState(
                                                                      () => selectedEffect =
                                                                          effect,
                                                                    ),
                                                                selectedColor:
                                                                    const Color(
                                                                      0xff8b5cf6,
                                                                    ),
                                                              ),
                                                            );
                                                          }).toList(),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      if (activeTool == 'filter')
                                        Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          children:
                                              const {
                                                'None': 'none',
                                                'Gray': 'grayscale(100%)',
                                                'Sepia': 'sepia(100%)',
                                                'Invert': 'invert(100%)',
                                                'Hue': 'hue-rotate(90deg)',
                                                'Contrast':
                                                    'contrast(150%) saturate(150%)',
                                              }.entries.map((entry) {
                                                final active =
                                                    selectedFilter ==
                                                    entry.value;
                                                return ChoiceChip(
                                                  label: Text(entry.key),
                                                  selected: active,
                                                  onSelected: (_) => setState(
                                                    () => selectedFilter =
                                                        entry.value,
                                                  ),
                                                );
                                              }).toList(),
                                        ),
                                      if (activeTool == 'draw')
                                        Wrap(
                                          spacing: 8,
                                          children: palette.map((color) {
                                            final active =
                                                selectedTextColor == color;
                                            return GestureDetector(
                                              onTap: () => setState(
                                                () => selectedTextColor = color,
                                              ),
                                              child: Container(
                                                width: 28,
                                                height: 28,
                                                decoration: BoxDecoration(
                                                  color: color,
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color: active
                                                        ? Colors.white
                                                        : Colors.transparent,
                                                    width: 2,
                                                  ),
                                                ),
                                              ),
                                            );
                                          }).toList(),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            );
          },
        );
        if (editorResult == null) return;

        storyText = editorResult['text'] as String?;
        storyBackgroundColor =
            (editorResult['backgroundColor'] as int?) ??
            const Color(0xff111827).value;
        storyTextColor = (editorResult['textColor'] as int?) ?? 0xffffffff;
        storyTextSize = (editorResult['fontSize'] as num?)?.toDouble() ?? 26;
        storyImageFilter = editorResult['imageFilter'] as String? ?? 'none';
        textStickers =
            (editorResult['storyStickers'] as List?)
                ?.cast<Map<String, dynamic>>() ??
            <Map<String, dynamic>>[];
        final drawingBytes = editorResult['drawingBytes'] as Uint8List?;

        final storyMediaBytes = editorResult['mediaBytes'] as Uint8List?;
        if (storyMediaBytes == null || storyMediaBytes.isEmpty) {
          _showMessage(context, 'Story media is missing. Please try again.');
          return;
        }

        final storageRef = FirebaseStorage.instance.ref(
          'stories/${user.uid}_${DateTime.now().millisecondsSinceEpoch}_${media.name}',
        );
        await storageRef.putData(
          storyMediaBytes,
          SettableMetadata(
            contentType: result == 'image' ? 'image/jpeg' : 'video/mp4',
          ),
        );
        mediaUrl = await storageRef.getDownloadURL();
        if (drawingBytes != null && drawingBytes.isNotEmpty) {
          final drawingRef = FirebaseStorage.instance.ref(
            'stories/${user.uid}_${DateTime.now().millisecondsSinceEpoch}_draw.png',
          );
          await drawingRef.putData(
            drawingBytes,
            SettableMetadata(contentType: 'image/png'),
          );
          storyDrawingUrl = await drawingRef.getDownloadURL();
        }
      }

      String? audioUrl;
      String? audioTitle;
      String? audioId;
      final audioChoice = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Add music?'),
          content: const Text(
            'Choose a track from the library or your device.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, 'skip'),
              child: const Text('Skip'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, 'device'),
              child: const Text('Device'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, 'library'),
              child: const Text('Audio library'),
            ),
          ],
        ),
      );
      if (audioChoice == 'library') {
        final audioSnapshot = await FirebaseFirestore.instance
            .collection('audios')
            .orderBy('usageCount', descending: true)
            .limit(30)
            .get();
        final selection =
            await showModalBottomSheet<
              QueryDocumentSnapshot<Map<String, dynamic>>
            >(
              context: context,
              backgroundColor: const Color(0xff171717),
              builder: (sheetContext) => SafeArea(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    const ListTile(
                      title: Text(
                        'Choose audio',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    ...audioSnapshot.docs.map(
                      (audio) => ListTile(
                        leading: const Icon(Icons.music_note_rounded),
                        title: Text(
                          '${audio.data()['title'] ?? 'Audio track'}',
                        ),
                        subtitle: Text(
                          '${audio.data()['artist'] ?? 'Viyou audio'}',
                        ),
                        onTap: () => Navigator.pop(sheetContext, audio),
                      ),
                    ),
                    if (audioSnapshot.docs.isEmpty)
                      const ListTile(title: Text('No tracks available')),
                  ],
                ),
              ),
            );
        if (selection != null) {
          audioUrl = selection.data()['audioUrl'] as String?;
          audioTitle = '${selection.data()['title'] ?? 'Audio track'}';
          audioId = selection.id;
        }
      } else if (audioChoice == 'device') {
        final selection = await FilePicker.pickFiles(type: FileType.audio);
        if (selection.isNotEmpty) {
          final audioFile = selection.single;
          final bytes = await audioFile.readAsBytes();
          if (bytes.isEmpty) {
            throw StateError('Selected audio file could not be read');
          }
          final contentType = switch (audioFile.extension?.toLowerCase()) {
            'm4a' => 'audio/mp4',
            'wav' => 'audio/wav',
            'ogg' => 'audio/ogg',
            'aac' => 'audio/aac',
            _ => 'audio/mpeg',
          };
          final audioRef = FirebaseStorage.instance.ref(
            'stories/${user.uid}_${DateTime.now().millisecondsSinceEpoch}_${audioFile.name}',
          );
          await audioRef.putData(
            bytes,
            SettableMetadata(contentType: contentType),
          );
          audioUrl = await audioRef.getDownloadURL();
          audioTitle = audioFile.name;
        }
      }

      final serializedStickers = textStickers.isEmpty
          ? null
          : jsonEncode(textStickers);
      final webTextLayers = textStickers.map((sticker) {
        final x = (sticker['x'] as num?)?.toDouble() ?? 0.5;
        final y = (sticker['y'] as num?)?.toDouble() ?? 0.5;
        final style = '${sticker['fontStyle'] ?? 'Bold'}';
        final effect = '${sticker['effect'] ?? 'None'}';
        final colorValue = (sticker['color'] as int?) ?? storyTextColor;
        final colorHex =
            '#${colorValue.toRadixString(16).padLeft(8, '0').substring(2)}';
        return <String, dynamic>{
          'text': '${sticker['text'] ?? ''}',
          'x': x * 100,
          'y': y * 100,
          'color': colorHex,
          'size': sticker['fontSize'] ?? storyTextSize,
          'font': style == 'Classic'
              ? 'serif'
              : style == 'Italic'
              ? 'cursive'
              : 'sans-serif',
          'bgColor': '#000000',
          'bgAlpha': effect == 'Glow' ? 0.25 : 0,
          'borderColor': '#ffffff',
          'borderSize': 0,
          'textOutlineColor': '#000000',
          'textOutlineSize': 0,
          'animation': effect == 'Bounce' ? 'bounce' : 'none',
          'rotation': 0,
          'opacity': 1,
          'spacing': 0,
          'zIndex': 20,
        };
      }).toList();
      final mentionNames = RegExp(r'@([\w_]+)')
          .allMatches(
            [
              storyText ?? '',
              ...textStickers.map((sticker) => '${sticker['text'] ?? ''}'),
            ].join(' '),
          )
          .map((match) => match.group(1)!.toLowerCase())
          .toSet();
      final mentionMap = <String, String>{};
      if (mentionNames.isNotEmpty) {
        final mentionSnapshot = await FirebaseFirestore.instance
            .collection('users')
            .where('usernameLower', whereIn: mentionNames.take(30).toList())
            .get();
        for (final profile in mentionSnapshot.docs) {
          final username = '${profile.data()['usernameLower'] ?? ''}';
          if (username.isNotEmpty) mentionMap[username] = profile.id;
        }
      }
      final mentionedUids = mentionMap.values.toSet().toList();
      final createdAt = DateTime.now();
      await FirebaseFirestore.instance.collection('stories').add({
        'authorUid': user.uid,
        'authorName': authorName,
        'authorPhoto': authorPhoto,
        'status': 'active',
        'timestamp': FieldValue.serverTimestamp(),
        'expiresAt': createdAt
            .add(const Duration(hours: 24))
            .toUtc()
            .toIso8601String(),
        'mediaType': result,
        'statusImage': result == 'image' ? mediaUrl : null,
        'statusVideo': result == 'video' ? mediaUrl : null,
        'statusMessage': storyText ?? null,
        'storyText': storyText ?? null,
        'storyBackgroundColor': storyBackgroundColor,
        'storyTextColor': storyTextColor,
        'storyTextSize': storyTextSize,
        'storyGradient':
            '#${storyBackgroundColor.toRadixString(16).padLeft(8, '0').substring(2)}',
        'textColor':
            '#${storyTextColor.toRadixString(16).padLeft(8, '0').substring(2)}',
        'textSize': storyTextSize,
        'textFont': 'sans-serif',
        'storyTextData': serializedStickers,
        'texts': webTextLayers,
        'mentionedUids': mentionedUids,
        'mentionMap': mentionMap,
        'storyTimeline': const <Map<String, dynamic>>[],
        'storyDrawing': storyDrawingUrl,
        'imageFilter': storyImageFilter,
        'audioData': audioUrl,
        'audioTitle': audioTitle,
        'audioSettings': audioUrl == null
            ? null
            : [
                {
                  'startTime': 0,
                  'duration': 15000,
                  'mediaStart': 0,
                  'volume': 1,
                },
              ],
        'mediaOverlays': const <Map<String, dynamic>>[],
        'likes': const <String>[],
        'viewers': const <Map<String, dynamic>>[],
        'viewedByUids': const <String>[],
        'seenBy': const <String>[],
      });
      if (audioId != null) {
        try {
          await FirebaseFirestore.instance
              .collection('audios')
              .doc(audioId)
              .update({'usageCount': FieldValue.increment(1)});
        } catch (error) {
          debugPrint('Could not update story audio usage: $error');
        }
      }
      for (final recipientUid in mentionedUids.where(
        (uid) => uid != user.uid,
      )) {
        await FirebaseFirestore.instance.collection('notifications').add({
          'recipientUid': recipientUid,
          'senderUid': user.uid,
          'senderName': authorName,
          'type': 'story_mention',
          'date': createdAt.toUtc().toIso8601String(),
          'read': false,
        });
      }

      if (!mounted) return;
      setState(() {});
      _showMessage(context, 'Story published');
    } catch (error) {
      if (!mounted) return;
      _showMessage(context, 'Story upload failed. Please try again.');
    }
  }

  Future<void> _openStoryViewer(
    String authorUid,
    List<Map<String, dynamic>> stories, {
    int startIndex = 0,
  }) async {
    if (stories.isEmpty) return;
    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (_) => _StoryViewerDialog(
        authorUid: authorUid,
        stories: stories,
        initialIndex: startIndex,
        onStoryShown: (storyId) => unawaited(_markStoryAsSeen(storyId)),
      ),
    );
    if (mounted) setState(() => _storiesFuture = _loadStoryGroups());
  }

  Widget _buildStories() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'Stories',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const Spacer(),
            if (FirebaseAuth.instance.currentUser != null)
              IconButton(
                onPressed: _showCreateStorySheet,
                icon: const Icon(
                  Icons.add_circle_rounded,
                  color: Color(0xfff59e0b),
                ),
                tooltip: 'Add story',
              ),
          ],
        ),
        const SizedBox(height: 12),
        FutureBuilder<List<List<Map<String, dynamic>>>>(
          future: _storiesFuture,
          builder: (context, snapshot) {
            final groups =
                snapshot.data ?? const <List<Map<String, dynamic>>>[];
            if (groups.isEmpty) return _emptyState('No active stories');
            return SizedBox(
              height: 128,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: groups.length,
                separatorBuilder: (_, __) => const SizedBox(width: 14),
                itemBuilder: (context, index) {
                  final group = groups[index];
                  final authorUid = '${group.first['authorUid'] ?? ''}';
                  final name = '${group.first['authorName'] ?? 'Creator'}';
                  final photo = group.first['authorPhoto'] as String?;
                  final currentUserUid = FirebaseAuth.instance.currentUser?.uid;
                  final isCurrentUser = authorUid == currentUserUid;
                  final storyCount = group.length;
                  final hasStory =
                      storyCount > 0 &&
                      '${group.first['status'] ?? ''}' != 'empty';
                  final groupSeen = group.any(_isStorySeenByCurrentUser);

                  return GestureDetector(
                    onTap: () {
                      if (isCurrentUser && !hasStory) {
                        _showCreateStorySheet();
                        return;
                      }
                      if (group.isEmpty) {
                        _showCreateStorySheet();
                        return;
                      }
                      _openStoryViewer(authorUid, group, startIndex: 0);
                    },
                    child: SizedBox(
                      width: 82,
                      child: Column(
                        children: [
                          TweenAnimationBuilder<double>(
                            tween: Tween<double>(begin: 0.96, end: 1),
                            duration: const Duration(milliseconds: 650),
                            curve: Curves.elasticOut,
                            builder: (context, scale, child) {
                              return AnimatedScale(
                                scale: scale,
                                duration: const Duration(milliseconds: 200),
                                curve: Curves.easeOutCubic,
                                child: child,
                              );
                            },
                            child: Stack(
                              children: [
                                AnimatedContainer(
                                  duration: const Duration(milliseconds: 220),
                                  padding: const EdgeInsets.all(2.25),
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: groupSeen
                                        ? const LinearGradient(
                                            colors: [
                                              Color(0xff3a3a3a),
                                              Color(0xff6b7280),
                                              Color(0xff9ca3af),
                                            ],
                                          )
                                        : const LinearGradient(
                                            colors: [
                                              Color(0xfff59e0b),
                                              Color(0xffec4899),
                                              Color(0xff8b5cf6),
                                            ],
                                          ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: groupSeen
                                            ? Colors.grey.withValues(
                                                alpha: 0.18,
                                              )
                                            : Colors.purple.withValues(
                                                alpha: 0.32,
                                              ),
                                        blurRadius: hasStory ? 10 : 0,
                                        spreadRadius: hasStory ? 1.5 : 0,
                                      ),
                                    ],
                                  ),
                                  child: CircleAvatar(
                                    radius: 31,
                                    backgroundColor: const Color(0xff262626),
                                    backgroundImage:
                                        photo == null || photo.isEmpty
                                        ? null
                                        : NetworkImage(photo),
                                    child: photo == null || photo.isEmpty
                                        ? Text(
                                            name.isNotEmpty
                                                ? name[0].toUpperCase()
                                                : 'C',
                                            style: const TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          )
                                        : null,
                                  ),
                                ),
                                if (isCurrentUser && !hasStory)
                                  Positioned(
                                    right: -2,
                                    bottom: 2,
                                    child: Container(
                                      width: 22,
                                      height: 22,
                                      decoration: const BoxDecoration(
                                        color: Color(0xfff59e0b),
                                        shape: BoxShape.circle,
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black54,
                                            blurRadius: 6,
                                            offset: Offset(0, 2),
                                          ),
                                        ],
                                      ),
                                      child: const Icon(
                                        Icons.add,
                                        size: 16,
                                        color: Colors.black,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          SizedBox(
                            width: 72,
                            child: Text(
                              isCurrentUser ? 'Your Story' : name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Colors.grey[400],
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _sectionTitle(String title, IconData icon, Color color) => Row(
    children: [
      Icon(icon, color: color, size: 20),
      const SizedBox(width: 8),
      Text(
        title,
        style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
      ),
    ],
  );

  Widget _buildCategories() => SizedBox(
    height: 38,
    child: ListView.separated(
      scrollDirection: Axis.horizontal,
      itemCount: _categories.length,
      separatorBuilder: (_, __) => const SizedBox(width: 8),
      itemBuilder: (context, index) {
        final category = _categories[index];
        final active = category == _selectedCategory;
        return ChoiceChip(
          label: Text(category),
          selected: active,
          onSelected: (_) {
            if (_selectedCategory == category) return;
            setState(() {
              _selectedCategory = category;
              _blogsFuture = _loadBlogs(
                feedMode: _selectedFeedMode,
                category: category,
              );
              _adsFuture = _loadActiveInFeedAds();
            });
          },
          selectedColor: const Color(0xff6366f1),
          backgroundColor: const Color(0xff151515),
          labelStyle: TextStyle(
            color: active ? Colors.white : Colors.grey[400],
            fontWeight: FontWeight.w600,
          ),
        );
      },
    ),
  );

  Widget _buildFeedFilters() {
    const filters = <(String, String)>[
      ('all', 'All Posts'),
      ('following', 'Following'),
      ('verified', 'Verified'),
      ('blogsOnly', 'Blogs'),
      ('videosOnly', 'Videos'),
    ];
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: filters.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final (mode, label) = filters[index];
          final selected = _selectedFeedMode == mode;
          return ChoiceChip(
            label: Text(label),
            selected: selected,
            onSelected: (_) => _selectFeedMode(mode),
            selectedColor: const Color(0xff6366f1),
            backgroundColor: const Color(0xff151515),
            labelStyle: TextStyle(
              color: selected ? Colors.white : Colors.grey[400],
              fontWeight: FontWeight.w600,
            ),
          );
        },
      ),
    );
  }

  Widget _buildFlicks() => Column(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
        child: Row(
          children: [
            Expanded(
              child: _flickModeTab(
                0,
                Icons.bolt_rounded,
                'Flicks',
                'Short videos',
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _flickModeTab(
                1,
                Icons.video_library_rounded,
                'Flicks Drama',
                'Episode playlists',
              ),
            ),
          ],
        ),
      ),
      Expanded(
        child: _flicksMode == 0
            ? _buildRegularFlicks()
            : _buildFlicksDramaFeed(),
      ),
    ],
  );

  Widget _flickModeTab(
    int value,
    IconData icon,
    String title,
    String subtitle,
  ) {
    final selected = _flicksMode == value;
    return Material(
      color: selected ? const Color(0xff211e31) : const Color(0xff111111),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: () => setState(() {
          _flicksMode = value;
          if (value == 1) {
            _flicksDramaFuture = loadFlicksDramaPlaylists(includeDemos: true);
          }
        }),
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                icon,
                color: selected
                    ? const Color(0xfff59e0b)
                    : const Color(0xff888888),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: selected ? Colors.white : Colors.white70,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.grey[500], fontSize: 10),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFlicksDramaFeed() => FutureBuilder<List<FlicksDramaPlaylist>>(
    future: _loadHomeDramaSuggestions(),
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const Center(child: CircularProgressIndicator());
      }
      if (snapshot.hasError) {
        return _emptyState('Flicks Drama could not be loaded. Please retry.');
      }
      final playlists = snapshot.data ?? const <FlicksDramaPlaylist>[];
      if (playlists.isEmpty)
        return _emptyState('No Flicks Drama playlists yet');
      return FlicksDramaFeed(playlists: playlists);
    },
  );

  Widget _buildRegularFlicks() {
    final flicksFuture = _flicksFuture;
    if (flicksFuture == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return FutureBuilder<List<BlogRecord>>(
      future: flicksFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting)
          return const Center(child: CircularProgressIndicator());
        final flicks = snapshot.data ?? const <BlogRecord>[];
        if (flicks.isEmpty) {
          return _emptyState('No Flicks published yet');
        }
        return PageView.builder(
          controller: _flicksPageController,
          scrollDirection: Axis.vertical,
          physics: _flickGestureActive
              ? const NeverScrollableScrollPhysics()
              : const PageScrollPhysics(),
          itemCount: flicks.length,
          onPageChanged: (index) {
            if (_flickGestureActive) {
              _flicksPageController.jumpToPage(_currentFlickIndex);
              return;
            }
            setState(() {
              _currentFlickIndex = index;
              _flickGestureActive = false;
            });
          },
          itemBuilder: (context, index) => _FlickPage(
            blog: flicks[index],
            isActive: index == _currentFlickIndex,
            onPinchChanged: (isPinching) {
              if (index != _currentFlickIndex ||
                  _flickGestureActive == isPinching) {
                return;
              }
              setState(() => _flickGestureActive = isPinching);
              if (!isPinching) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _flicksPageController.hasClients) {
                    _flicksPageController.jumpToPage(_currentFlickIndex);
                  }
                });
              }
            },
          ),
        );
      },
    );
  }

  Future<void> _openVideo(BlogRecord video) async {
    if (hasPlayableMediaSource(video.video) ||
        hasPlayableMediaSource(video.youtubeUrl)) {
      await Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: video)),
      );
      return;
    }
    _showMessage(context, 'This flick is not playable yet');
  }

  Future<void> _openWebsite(String url) async {
    final uri = Uri.tryParse(url);
    if (uri != null && await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else if (mounted) {
      _showMessage(context, 'Unable to open this link');
    }
  }

  Future<void> _showUploadDialog() async {
    if (FirebaseAuth.instance.currentUser == null) {
      await _showAuthDialog();
      return;
    }

    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ViyouCreatePage(
          onPublished: () {
            setState(() {
              _blogsFuture = _loadBlogs(
                feedMode: _selectedFeedMode,
                category: _selectedCategory,
              );
              _flickSuggestionsFuture = _loadHomeFlickSuggestions();
              _flicksDramaFuture = loadFlicksDramaPlaylists(includeDemos: true);
              if (_flicksFuture != null) _flicksFuture = _loadFlicks();
              if (_profileFuture != null) _profileFuture = _loadProfile();
              if (_profileDramaFuture != null) {
                _profileDramaFuture = _profileUserId == null
                    ? Future.value(const <FlicksDramaPlaylist>[])
                    : loadFlicksDramaPlaylists(
                        authorUid: _profileUserId,
                        includePrivate: true,
                      );
              }
            });
          },
        ),
      ),
    );
  }

  Widget _buildProfile() => FutureBuilder<UserProfile>(
    future: _profileFuture,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const Center(child: CircularProgressIndicator());
      }
      final profile = snapshot.data ?? UserProfile.empty;
      final blogs = profile.postsList
          .where(
            (post) =>
                post.status == 'published' &&
                !post.isFlicker &&
                post.video == null,
          )
          .toList();
      final flicks = profile.postsList
          .where((post) => post.status == 'published' && post.isFlicker)
          .toList();
      final videos = profile.postsList
          .where(
            (post) =>
                post.status == 'published' &&
                !post.isFlicker &&
                post.video != null,
          )
          .toList();
      final tabs = [blogs, flicks, videos];
      return RefreshIndicator(
        onRefresh: _refreshProfile,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(14, 18, 14, 0),
              sliver: SliverToBoxAdapter(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 900),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Column(
                              children: [
                                Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    CircleAvatar(
                                      radius: 46,
                                      backgroundImage: profile.photoUrl == null
                                          ? null
                                          : NetworkImage(profile.photoUrl!),
                                      child: profile.photoUrl == null
                                          ? Text(
                                              profile.name.isEmpty
                                                  ? '?'
                                                  : profile.name[0]
                                                        .toUpperCase(),
                                              style: const TextStyle(
                                                fontSize: 30,
                                              ),
                                            )
                                          : null,
                                    ),
                                    Positioned(
                                      right: -2,
                                      bottom: -2,
                                      child: Material(
                                        color: const Color(0xfff59e0b),
                                        shape: const CircleBorder(),
                                        child: IconButton(
                                          onPressed: _changeProfilePhoto,
                                          icon: const Icon(
                                            Icons.camera_alt_outlined,
                                            color: Colors.black,
                                            size: 18,
                                          ),
                                          tooltip: 'Change profile photo',
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          profile.name.isEmpty
                                              ? 'Viyou creator'
                                              : profile.name,
                                          style: const TextStyle(
                                            fontSize: 22,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (profile.username.isNotEmpty)
                                    Text(
                                      '@${profile.username}',
                                      style: TextStyle(color: Colors.grey[500]),
                                    ),
                                  if (profile.userId.isNotEmpty)
                                    Text(
                                      'ID: ${profile.userId}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: Colors.grey[600],
                                        fontSize: 12,
                                      ),
                                    ),
                                  const SizedBox(height: 12),
                                  Wrap(
                                    spacing: 16,
                                    runSpacing: 6,
                                    children: [
                                      Text('${profile.posts} Posts'),
                                      InkWell(
                                        onTap: () =>
                                            _openConnections('followers'),
                                        child: Text(
                                          '${profile.followers} Followers',
                                        ),
                                      ),
                                      InkWell(
                                        onTap: () =>
                                            _openConnections('following'),
                                        child: Text(
                                          '${profile.following} Following',
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (profile.bio.isNotEmpty) ...[
                                    const SizedBox(height: 10),
                                    Text(
                                      profile.bio,
                                      style: TextStyle(color: Colors.grey[300]),
                                    ),
                                  ],
                                  if (profile.email.isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      profile.email,
                                      style: TextStyle(
                                        color: Colors.grey[500],
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 24),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              _profileActionChip(
                                icon: Icons.playlist_play_rounded,
                                label: 'Playlist',
                                onPressed: _createPlaylistFromProfile,
                              ),
                              const SizedBox(width: 8),
                              _profileActionChip(
                                icon: Icons.schedule_rounded,
                                label: 'Schedule',
                                onPressed: _showScheduledContent,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              _profileTabChip(
                                0,
                                Icons.article_outlined,
                                'Blogs',
                              ),
                              _profileTabChip(1, Icons.bolt, 'Flicks'),
                              _profileTabChip(
                                2,
                                Icons.play_circle_outline,
                                'Videos',
                              ),
                              _profileTabChip(
                                3,
                                Icons.video_library_rounded,
                                'Flicks Drama',
                              ),
                              _profileTabChip(4, Icons.edit_note, 'Drafts'),
                              _profileTabChip(
                                5,
                                Icons.favorite_border,
                                'Liked',
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 18),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_profileSection < 3 && tabs[_profileSection].isEmpty)
              SliverToBoxAdapter(
                child: _emptyState(
                  _profileSection == 1
                      ? 'No flicks published yet'
                      : 'Nothing here yet',
                ),
              ),
            if (_profileSection < 3 && tabs[_profileSection].isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                sliver: SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 900),
                        child: _livePostCard(
                          tabs[_profileSection][index],
                          showPromoteAction: true,
                        ),
                      ),
                    ),
                    childCount: tabs[_profileSection].length,
                  ),
                ),
              ),
            if (_profileSection == 3)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                sliver: SliverToBoxAdapter(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 900),
                      child: _profileDramaSection(_profileDramaFuture),
                    ),
                  ),
                ),
              ),
            if (_profileSection == 4 || _profileSection == 5)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                sliver: SliverToBoxAdapter(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 900),
                      child: _profileSection == 4
                          ? _profileCollection('draft', 'No drafts yet')
                          : _profileCollection('liked', 'No liked videos yet'),
                    ),
                  ),
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 100)),
          ],
        ),
      );
    },
  );

  Widget _profileDramaSection(Future<List<FlicksDramaPlaylist>>? future) {
    if (future == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return FutureBuilder<List<FlicksDramaPlaylist>>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _emptyState('Could not load Flicks Drama playlists');
        }
        final playlists = snapshot.data ?? const <FlicksDramaPlaylist>[];
        if (playlists.isEmpty) {
          return _emptyState('No Flicks Drama playlists yet');
        }
        return LayoutBuilder(
          builder: (context, constraints) {
            final columns = constraints.maxWidth >= 700 ? 4 : 2;
            return GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: playlists.length,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
                childAspectRatio: 0.62,
              ),
              itemBuilder: (context, index) {
                final playlist = playlists[index];
                return FlicksDramaPlaylistCard(
                  playlist: playlist,
                  onTap: () =>
                      _openFlicksDramaPlaylist(playlist, playlists: playlists),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _profileCollection(String type, String emptyMessage) {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return _emptyState('Please login to view this tab');
    final query = type == 'draft'
        ? FirebaseFirestore.instance
              .collection('blogs')
              .where('authorUid', isEqualTo: user.uid)
              .where('status', isEqualTo: 'draft')
              .limit(30)
        : FirebaseFirestore.instance
              .collection('blogs')
              .where('likes', arrayContains: user.uid)
              .limit(30);
    final future = _profileCollectionFutures.putIfAbsent(type, query.get);
    return FutureBuilder<QuerySnapshot<Map<String, dynamic>>>(
      future: future,
      builder: (context, snapshot) {
        final posts =
            snapshot.data?.docs
                .map(BlogRecord.fromDocument)
                .where(
                  (post) => type == 'draft'
                      ? post.status == 'draft'
                      : post.status == 'published',
                )
                .toList() ??
            [];
        if (snapshot.connectionState == ConnectionState.waiting)
          return const Center(child: CircularProgressIndicator());
        if (posts.isEmpty) return _emptyState(emptyMessage);
        return Column(children: posts.map(_livePostCard).toList());
      },
    );
  }

  Widget _buildMessages() {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return _emptyState('Please login to view messages');
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: FirebaseFirestore.instance
          .collection('conversations')
          .where('participants', arrayContains: user.uid)
          .snapshots(),
      builder: (context, snapshot) {
        final search = _messageSearchController.text.trim().toLowerCase();
        final conversations =
            (snapshot.data?.docs ?? []).where((conversation) {
              final data = conversation.data();
              final participants = List<String>.from(
                data['participants'] ?? const [],
              );
              final otherUid = participants.firstWhere(
                (id) => id != user.uid,
                orElse: () => '',
              );
              final details = Map<String, dynamic>.from(
                data['participantDetails'] ?? const {},
              );
              final other = Map<String, dynamic>.from(
                details[otherUid] ?? const {},
              );
              final last = Map<String, dynamic>.from(
                data['lastMessage'] ?? const {},
              );
              final searchable =
                  '${other['name'] ?? ''} ${other['username'] ?? ''} ${last['text'] ?? ''}'
                      .toLowerCase();
              return search.isEmpty || searchable.contains(search);
            }).toList()..sort((a, b) {
              final aLast = Map<String, dynamic>.from(
                a.data()['lastMessage'] ?? const {},
              );
              final bLast = Map<String, dynamic>.from(
                b.data()['lastMessage'] ?? const {},
              );
              return _messageDate(
                bLast['timestamp'],
              ).compareTo(_messageDate(aLast['timestamp']));
            });
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Messages',
                      style: TextStyle(
                        fontSize: 25,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton.filledTonal(
                    onPressed: _showNewChatDialog,
                    icon: const Icon(Icons.edit_rounded),
                    tooltip: 'New chat',
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: TextField(
                controller: _messageSearchController,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: 'Search chats',
                  prefixIcon: const Icon(Icons.search_rounded),
                  filled: true,
                  fillColor: const Color(0xff181818),
                  suffixIcon: _messageSearchController.text.isEmpty
                      ? null
                      : IconButton(
                          onPressed: () {
                            _messageSearchController.clear();
                            setState(() {});
                          },
                          icon: const Icon(Icons.close_rounded),
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Expanded(
              child: conversations.isEmpty
                  ? _emptyState(
                      search.isEmpty
                          ? 'No conversations yet'
                          : 'No chats match your search',
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(10, 0, 10, 100),
                      itemCount: conversations.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 2),
                      itemBuilder: (context, index) {
                        final data = conversations[index].data();
                        final participants = List<String>.from(
                          data['participants'] ?? const [],
                        );
                        final otherUid = participants.firstWhere(
                          (id) => id != user.uid,
                          orElse: () => '',
                        );
                        final details = Map<String, dynamic>.from(
                          data['participantDetails'] ?? const {},
                        );
                        final other = Map<String, dynamic>.from(
                          details[otherUid] ?? const {},
                        );
                        final otherPhoto = _creatorAvatarProvider(
                          other['photoURL'] is String
                              ? other['photoURL'] as String
                              : null,
                        );
                        final last = Map<String, dynamic>.from(
                          data['lastMessage'] ?? const {},
                        );
                        final unread =
                            last['isRead'] == false &&
                            last['senderUid'] != user.uid;
                        final time = _messageDate(last['timestamp']);
                        return Card(
                          margin: EdgeInsets.zero,
                          color: unread
                              ? const Color(0xff19162a)
                              : const Color(0xff111111),
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 5,
                            ),
                            leading: InkWell(
                              onTap: otherUid.isEmpty
                                  ? null
                                  : () => _openCreatorProfilePage(
                                      context,
                                      otherUid,
                                    ),
                              customBorder: const CircleBorder(),
                              child: Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  CircleAvatar(
                                    radius: 26,
                                    backgroundImage: otherPhoto,
                                    child: otherPhoto == null
                                        ? const Icon(
                                            Icons.person_outline_rounded,
                                          )
                                        : null,
                                  ),
                                  if (unread)
                                    Positioned(
                                      right: -2,
                                      bottom: -1,
                                      child: Container(
                                        width: 13,
                                        height: 13,
                                        decoration: const BoxDecoration(
                                          color: Color(0xff10b981),
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    onTap: otherUid.isEmpty
                                        ? null
                                        : () => _openCreatorProfilePage(
                                            context,
                                            otherUid,
                                          ),
                                    child: Text(
                                      '${other['name'] ?? 'User'}',
                                      style: TextStyle(
                                        fontWeight: unread
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                                Text(
                                  _formatMessageTime(time),
                                  style: TextStyle(
                                    color: unread
                                        ? const Color(0xff10b981)
                                        : Colors.grey[500],
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                            subtitle: Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                '${last['text'] ?? last['content'] ?? 'Start a conversation'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: unread
                                      ? Colors.white
                                      : Colors.grey[500],
                                  fontWeight: unread
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => ViyouChatPage(
                                  partnerUid: otherUid,
                                  partnerName: '${other['name'] ?? 'User'}',
                                  partnerPhoto: other['photoURL'] as String?,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  DateTime _messageDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    return DateTime.tryParse('$value') ?? DateTime(1970);
  }

  String _formatMessageTime(DateTime value) {
    if (value.year == 1970) return '';
    final now = DateTime.now();
    if (now.difference(value).inDays == 0) {
      final hour = value.hour % 12 == 0 ? 12 : value.hour % 12;
      final minute = value.minute.toString().padLeft(2, '0');
      return '$hour:$minute ${value.hour >= 12 ? 'PM' : 'AM'}';
    }
    return '${value.day}/${value.month}/${value.year}';
  }

  Future<void> _showNewChatDialog() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final currentUser = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final following = List<String>.from(
      currentUser.data()?['following'] ?? const <dynamic>[],
    );
    final snapshots = await Future.wait(
      following.map(
        (uid) => FirebaseFirestore.instance.collection('users').doc(uid).get(),
      ),
    );
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (_) => SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'Start a new chat',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
            ),
            if (snapshots.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Follow someone to start a chat.'),
              ),
            ...snapshots.where((doc) => doc.exists).map((doc) {
              final data = doc.data() ?? <String, dynamic>{};
              final photo = _creatorAvatarProvider(
                data['photoURL'] is String ? data['photoURL'] as String : null,
              );
              return ListTile(
                leading: InkWell(
                  onTap: () => _openCreatorProfilePage(context, doc.id),
                  customBorder: const CircleBorder(),
                  child: CircleAvatar(
                    backgroundImage: photo,
                    child: photo == null ? const Icon(Icons.person) : null,
                  ),
                ),
                title: InkWell(
                  onTap: () => _openCreatorProfilePage(context, doc.id),
                  child: Text('${data['name'] ?? 'User'}'),
                ),
                subtitle: Text('@${data['username'] ?? ''}'),
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ViyouChatPage(
                        partnerUid: doc.id,
                        partnerName: '${data['name'] ?? 'User'}',
                        partnerPhoto: data['photoURL'] as String?,
                      ),
                    ),
                  );
                },
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebar() => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: const Color(0xff101010),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: Colors.white.withValues(alpha: .06)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Your profile',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
        ),
        const SizedBox(height: 16),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const CircleAvatar(
            child: Icon(Icons.person_outline_rounded),
          ),
          title: Text(
            FirebaseAuth.instance.currentUser?.email ?? 'Login to view profile',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: const Text('Open Profile'),
          onTap: () => _selectTab(4),
        ),
      ],
    ),
  );

  Widget _buildPlaceholderTab() => Center(
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(
          [
            Icons.home_rounded,
            Icons.bolt_rounded,
            Icons.add_box_outlined,
            Icons.chat_bubble_outline_rounded,
            Icons.person_outline_rounded,
          ][_selectedTab],
          size: 58,
          color: const Color(0xff6366f1),
        ),
        const SizedBox(height: 14),
        Text(
          ['Home', 'Flicks', 'Create', 'Messages', 'Profile'][_selectedTab],
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Text(
          'This screen is ready for the next UI pass',
          style: TextStyle(color: Colors.grey[500]),
        ),
      ],
    ),
  );

  Widget _buildBottomNavigation() => FutureBuilder<UserProfile>(
    future: _profileUserId == FirebaseAuth.instance.currentUser?.uid
        ? _profileFuture
        : null,
    builder: (context, snapshot) {
      final profile = snapshot.data ?? UserProfile.empty;
      final photo =
          profile.photoUrl ?? FirebaseAuth.instance.currentUser?.photoURL;
      final hasPhoto = photo != null && photo.isNotEmpty;
      final profileIcon = CircleAvatar(
        radius: 12,
        backgroundColor: const Color(0xff2a2a2a),
        backgroundImage: hasPhoto ? NetworkImage(photo) : null,
        child: hasPhoto
            ? null
            : const Icon(Icons.person_outline_rounded, size: 17),
      );
      return NavigationBar(
        backgroundColor: const Color(0xff0f0f0f),
        indicatorColor: const Color(0xff28215a),
        selectedIndex: _selectedTab,
        onDestinationSelected: (index) {
          if (index == 2) {
            _showUploadDialog();
          } else {
            _selectTab(index);
          }
        },
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home_rounded),
            label: 'Home',
          ),
          const NavigationDestination(
            icon: Icon(Icons.bolt_outlined),
            selectedIcon: Icon(Icons.bolt_rounded),
            label: 'Flicks',
          ),
          const NavigationDestination(
            icon: Icon(Icons.add_circle_outline_rounded),
            selectedIcon: Icon(Icons.add_circle_rounded),
            label: 'Create',
          ),
          const NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline_rounded),
            selectedIcon: Icon(Icons.chat_bubble_rounded),
            label: 'Messages',
          ),
          NavigationDestination(
            icon: profileIcon,
            selectedIcon: profileIcon,
            label: 'Profile',
          ),
        ],
      );
    },
  );

  Future<void> _showAuthDialog() async {
    final emailController = TextEditingController();
    final passwordController = TextEditingController();
    var isSignup = false;
    var isBusy = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xff151515),
          title: Text(
            isSignup ? 'Create Viyou.in account' : 'Login to Viyou.in',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: emailController,
                keyboardType: isSignup
                    ? TextInputType.emailAddress
                    : TextInputType.text,
                decoration: InputDecoration(
                  labelText: isSignup ? 'Email' : 'Email or Unique ID',
                ),
              ),
              TextField(
                controller: passwordController,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Password'),
              ),
            ],
          ),
          actions: [
            FilledButton.icon(
              onPressed: isBusy ? null : () => _signInWithGoogle(dialogContext),
              icon: const Icon(Icons.login_rounded),
              label: const Text('Continue with Google'),
            ),
            TextButton(
              onPressed: isBusy
                  ? null
                  : () => setDialogState(() => isSignup = !isSignup),
              child: Text(
                isSignup ? 'Already have an account?' : 'Create account',
              ),
            ),
            FilledButton(
              onPressed: isBusy
                  ? null
                  : () async {
                      final identifier = emailController.text.trim();
                      final password = passwordController.text;
                      if (identifier.isEmpty || password.length < 6) {
                        _showMessage(
                          context,
                          'Enter your email or Unique ID and a 6+ character password',
                        );
                        return;
                      }
                      setDialogState(() => isBusy = true);
                      try {
                        UserCredential result;
                        if (isSignup) {
                          result = await FirebaseAuth.instance
                              .createUserWithEmailAndPassword(
                                email: identifier,
                                password: password,
                              );
                          await FirebaseFirestore.instance
                              .collection('users')
                              .doc(result.user!.uid)
                              .set({
                                'email': identifier,
                                'name': identifier.split('@').first,
                                'createdAt': FieldValue.serverTimestamp(),
                              }, SetOptions(merge: true));
                        } else {
                          final email = await _resolveEmailLoginIdentifier(
                            identifier,
                          );
                          if (email == null) {
                            setDialogState(() => isBusy = false);
                            _showMessage(
                              context,
                              'Invalid email or Unique ID. Please try again.',
                            );
                            return;
                          }
                          result = await FirebaseAuth.instance
                              .signInWithEmailAndPassword(
                                email: email,
                                password: password,
                              );
                        }
                        if (dialogContext.mounted) Navigator.pop(dialogContext);
                        if (mounted) {
                          setState(() {
                            _profileFuture = null;
                            _profileUserId = null;
                          });
                        }
                        _showMessage(
                          context,
                          isSignup ? 'Account created' : 'Welcome back',
                        );
                      } on FirebaseAuthException catch (error) {
                        setDialogState(() => isBusy = false);
                        _showMessage(
                          context,
                          error.message ?? 'Authentication failed',
                        );
                      } on FirebaseException catch (error) {
                        setDialogState(() => isBusy = false);
                        _showMessage(
                          context,
                          error.message ?? 'Could not verify that Unique ID.',
                        );
                      }
                    },
              child: Text(isSignup ? 'Sign up' : 'Login'),
            ),
          ],
        ),
      ),
    );
    emailController.dispose();
    passwordController.dispose();
  }

  Future<void> _signInWithGoogle(BuildContext dialogContext) async {
    try {
      await GoogleSignIn.instance.initialize();
      final googleUser = await GoogleSignIn.instance.authenticate();
      final googleAuth = googleUser.authentication;
      final credential = GoogleAuthProvider.credential(
        idToken: googleAuth.idToken,
      );
      final result = await FirebaseAuth.instance.signInWithCredential(
        credential,
      );
      await FirebaseFirestore.instance
          .collection('users')
          .doc(result.user!.uid)
          .set({
            'name': result.user!.displayName,
            'email': result.user!.email,
            'photoURL': result.user!.photoURL,
          }, SetOptions(merge: true));
      if (dialogContext.mounted) Navigator.pop(dialogContext);
      if (mounted) {
        setState(() {
          _profileFuture = null;
          _profileUserId = null;
        });
        _showMessage(context, 'Welcome to Viyou.in');
      }
    } on GoogleSignInException catch (error) {
      _showMessage(context, error.description ?? 'Google sign-in cancelled');
    } on FirebaseAuthException catch (error) {
      _showMessage(context, error.message ?? 'Google sign-in failed');
    }
  }

  void _showMessage(BuildContext context, String message) =>
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
        );
}

class ViyouPromotionHelper {
  static bool _matchesCategory(
    String? category,
    List<dynamic>? targetCategories,
  ) {
    if (category == null || category.isEmpty) return true;
    if (targetCategories == null || targetCategories.isEmpty) return true;
    final values = targetCategories.whereType<String>().toList();
    return values.contains(category) || values.contains('All');
  }

  static List<String> normalizeMediaGallery(
    List<dynamic>? images, {
    int maxCount = 5,
  }) {
    if (images == null || images.isEmpty) return const <String>[];
    final unique = <String>[];
    for (final image in images) {
      final value = image?.toString().trim() ?? '';
      if (value.isEmpty) continue;
      if (!unique.contains(value)) unique.add(value);
      if (unique.length >= maxCount) break;
    }
    return unique;
  }

  static bool isMediaGalleryValid(List<dynamic>? images, {int maxCount = 5}) {
    final normalized = normalizeMediaGallery(images, maxCount: maxCount);
    return normalized.isNotEmpty && normalized.length <= maxCount;
  }

  static bool isVideoDurationValid(
    num? durationSeconds, {
    int maxSeconds = 60,
  }) {
    if (durationSeconds == null) return true;
    final value = durationSeconds.toDouble();
    return value <= maxSeconds;
  }

  static List<Map<String, dynamic>> filterApprovedPromotions(
    List<Map<String, dynamic>> promos, {
    required String type,
    String? category,
  }) {
    final normalizedType = type == 'blogad' ? 'blog_ad' : type;
    final now = DateTime.now();
    final filtered = promos.where((promo) {
      final rawType = '${promo['type'] ?? ''}';
      final promoType = rawType == 'blogad' ? 'blog_ad' : rawType;
      final promoStatus = '${promo['status'] ?? ''}';
      if (promoStatus != 'approved' || promoType != normalizedType)
        return false;
      if (!_matchesCategory(
        category,
        (promo['targetCategories'] as List?) ?? const [],
      )) {
        return false;
      }
      final expiry = promo['promoExpiry'];
      if (expiry is String && expiry.isNotEmpty) {
        final parsed = DateTime.tryParse(expiry);
        if (parsed != null && parsed.isBefore(now)) return false;
      }
      if (promoType == 'preroll' || promoType == 'blog_ad') {
        final goal = (promo['impressions_goal'] as num?)?.toInt() ?? 0;
        final served = (promo['impressions_served'] as num?)?.toInt() ?? 0;
        if (goal > 0 && served >= goal) return false;
      }
      return true;
    }).toList();
    return filtered;
  }
}

class BlogRecord {
  const BlogRecord({
    required this.id,
    required this.title,
    required this.category,
    required this.author,
    required this.content,
    required this.date,
    required this.isFlicker,
    required this.likesCount,
    this.viewsCount = 0,
    required this.commentsCount,
    required this.status,
    this.isPromoted = false,
    this.promoFrequency = 0,
    this.promoExpiry,
    this.isLiked = false,
    this.authorPhoto,
    this.image,
    this.images = const [],
    this.thumbnail,
    this.video,
    this.videoQualities = const {},
    this.youtubeUrl,
    this.authorUid,
    this.audioUrl,
    this.audioTitle,
    this.isOriginalAudio = true,
    this.duration = 0,
    this.flickStartTime = 0,
    this.flickEndTime,
    this.dramaPlaylistId,
    this.dramaName,
    this.episodeNumber,
    this.isDramaEpisode = false,
    this.authorVerified = false,
    this.visibility = 'public',
  });

  final String title;
  final String id;
  final String category;
  final String author;
  final String content;
  final DateTime date;
  final bool isFlicker;
  final int likesCount;
  final int viewsCount;
  final int commentsCount;
  final String status;
  final bool isPromoted;
  final int promoFrequency;
  final DateTime? promoExpiry;
  final bool isLiked;
  final String? authorPhoto;
  final String? image;
  final List<String> images;
  final String? thumbnail;
  final String? video;
  final Map<String, String> videoQualities;
  final String? youtubeUrl;
  final String? authorUid;
  final String? audioUrl;
  final String? audioTitle;
  final bool isOriginalAudio;
  final double duration;
  final double flickStartTime;
  final double? flickEndTime;
  final String? dramaPlaylistId;
  final String? dramaName;
  final int? episodeNumber;
  final bool isDramaEpisode;
  final bool authorVerified;
  final String visibility;

  String? get primaryImage {
    if (thumbnail != null && thumbnail!.isNotEmpty) return thumbnail;
    if (image != null && image!.isNotEmpty) return image;
    return images.isEmpty ? null : images.first;
  }

  List<String> get imageSources {
    final sources = <String>[];
    void add(String? value) {
      if (value != null && value.isNotEmpty && !sources.contains(value)) {
        sources.add(value);
      }
    }

    add(thumbnail);
    add(image);
    for (final value in images) {
      add(value);
    }
    return sources;
  }

  factory BlogRecord.fromDocument(
    QueryDocumentSnapshot<Map<String, dynamic>> document,
  ) {
    final data = document.data();
    final dateValue = data['date'];
    final parsedDate = dateValue is Timestamp
        ? dateValue.toDate()
        : DateTime.tryParse('$dateValue') ?? DateTime(1970);
    final likes = data['likes'];
    final comments = data['comments'];
    return BlogRecord(
      id: document.id,
      title: '${data['title'] ?? 'Untitled'}',
      category: '${data['category'] ?? 'Others'}',
      author: '${data['author'] ?? 'Viyou creator'}',
      content: '${data['content'] ?? ''}',
      date: parsedDate,
      isFlicker: data['isFlicker'] == true,
      likesCount: likes is List ? likes.length : (likes is int ? likes : 0),
      viewsCount:
          ((data['longVideoViews'] ?? data['views']) as num?)?.toInt() ?? 0,
      commentsCount: comments is List
          ? comments.length
          : (comments is int ? comments : 0),
      status: '${data['status'] ?? 'published'}',
      isPromoted: data['isPromoted'] == true,
      promoFrequency: (data['promoFrequency'] as num?)?.toInt() ?? 0,
      promoExpiry: DateTime.tryParse('${data['promoExpiry'] ?? ''}'),
      isLiked: _currentUserLikes(data['likes']),
      authorPhoto: data['authorPhoto'] as String?,
      image: data['image'] as String?,
      images: data['images'] is List
          ? (data['images'] as List).whereType<String>().toList()
          : const [],
      thumbnail: data['thumbnail'] as String?,
      video: data['video'] as String?,
      videoQualities: data['videoQualities'] is Map
          ? Map<String, String>.from(
              (data['videoQualities'] as Map).map(
                (key, value) => MapEntry('$key', '$value'),
              ),
            )
          : const {},
      youtubeUrl: data['youtubeUrl'] as String?,
      authorUid: data['authorUid'] as String?,
      audioUrl: data['audioUrl'] as String?,
      audioTitle: data['audioTitle'] as String?,
      isOriginalAudio: data['isOriginalAudio'] != false,
      duration: (data['duration'] as num?)?.toDouble() ?? 0,
      flickStartTime: (data['flickStartTime'] as num?)?.toDouble() ?? 0,
      flickEndTime: (data['flickEndTime'] as num?)?.toDouble(),
      dramaPlaylistId: (data['dramaPlaylistId'] ?? data['dramaId']) as String?,
      dramaName: data['dramaName'] as String?,
      episodeNumber: (data['episodeNumber'] as num?)?.toInt(),
      isDramaEpisode: data['isDramaEpisode'] == true,
      authorVerified: data['authorVerified'] == true,
      visibility: '${data['visibility'] ?? 'public'}',
    );
  }

  factory BlogRecord.fromMap(String id, Map<String, dynamic> data) {
    final dateValue = data['date'];
    return BlogRecord(
      id: id,
      title: '${data['title'] ?? 'Untitled'}',
      category: '${data['category'] ?? 'Others'}',
      author: '${data['author'] ?? 'Viyou creator'}',
      content: '${data['content'] ?? ''}',
      date: dateValue is Timestamp
          ? dateValue.toDate()
          : DateTime.tryParse('$dateValue') ?? DateTime(1970),
      isFlicker: data['isFlicker'] == true,
      likesCount: data['likes'] is List
          ? (data['likes'] as List).length
          : (data['likes'] is int ? data['likes'] : 0),
      viewsCount:
          ((data['longVideoViews'] ?? data['views']) as num?)?.toInt() ?? 0,
      commentsCount: data['comments'] is List
          ? (data['comments'] as List).length
          : 0,
      status: '${data['status'] ?? 'published'}',
      isPromoted: data['isPromoted'] == true,
      promoFrequency: (data['promoFrequency'] as num?)?.toInt() ?? 0,
      promoExpiry: DateTime.tryParse('${data['promoExpiry'] ?? ''}'),
      isLiked: _currentUserLikes(data['likes']),
      authorPhoto: data['authorPhoto'] as String?,
      image: data['image'] as String?,
      images: data['images'] is List
          ? (data['images'] as List).whereType<String>().toList()
          : const [],
      thumbnail: data['thumbnail'] as String?,
      video: data['video'] as String?,
      videoQualities: data['videoQualities'] is Map
          ? Map<String, String>.from(
              (data['videoQualities'] as Map).map(
                (key, value) => MapEntry('$key', '$value'),
              ),
            )
          : const {},
      youtubeUrl: data['youtubeUrl'] as String?,
      authorUid: data['authorUid'] as String?,
      audioUrl: data['audioUrl'] as String?,
      audioTitle: data['audioTitle'] as String?,
      isOriginalAudio: data['isOriginalAudio'] != false,
      duration: (data['duration'] as num?)?.toDouble() ?? 0,
      flickStartTime: (data['flickStartTime'] as num?)?.toDouble() ?? 0,
      flickEndTime: (data['flickEndTime'] as num?)?.toDouble(),
      dramaPlaylistId: (data['dramaPlaylistId'] ?? data['dramaId']) as String?,
      dramaName: data['dramaName'] as String?,
      episodeNumber: (data['episodeNumber'] as num?)?.toInt(),
      isDramaEpisode: data['isDramaEpisode'] == true,
      authorVerified: data['authorVerified'] == true,
      visibility: '${data['visibility'] ?? 'public'}',
    );
  }

  static bool _currentUserLikes(Object? value) {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    return uid != null &&
        value is List &&
        value.whereType<String>().contains(uid);
  }
}

class _BlogImageCarousel extends StatefulWidget {
  const _BlogImageCarousel({required this.images});

  final List<String> images;

  @override
  State<_BlogImageCarousel> createState() => _BlogImageCarouselState();
}

class _BlogImageCarouselState extends State<_BlogImageCarousel> {
  final PageController _pageController = PageController();
  int _currentPage = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Widget _image(String source) {
    if (source.startsWith('data:image/')) {
      final comma = source.indexOf(',');
      if (comma > 0) {
        try {
          return Image.memory(
            base64Decode(source.substring(comma + 1)),
            fit: BoxFit.cover,
            cacheWidth: 960,
            errorBuilder: (_, __, ___) => _fallback(),
          );
        } catch (_) {
          return _fallback();
        }
      }
    }
    return Image.network(
      source,
      fit: BoxFit.cover,
      cacheWidth: 960,
      errorBuilder: (_, __, ___) => _fallback(),
    );
  }

  Widget _fallback() => Container(
    color: const Color(0xff202020),
    alignment: Alignment.center,
    child: const Icon(Icons.image_not_supported_outlined, size: 42),
  );

  @override
  Widget build(BuildContext context) {
    if (widget.images.isEmpty) return _fallback();
    return AspectRatio(
      aspectRatio: 4 / 3,
      child: Stack(
        fit: StackFit.expand,
        children: [
          PageView.builder(
            controller: _pageController,
            itemCount: widget.images.length,
            physics: const PageScrollPhysics(),
            allowImplicitScrolling: true,
            onPageChanged: (page) => setState(() => _currentPage = page),
            itemBuilder: (_, index) => _image(widget.images[index]),
          ),
          if (widget.images.length > 1)
            Positioned(
              top: 10,
              right: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .68),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  '${_currentPage + 1}/${widget.images.length}',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          if (widget.images.length > 1 && _currentPage > 0)
            Positioned(
              left: 8,
              top: 0,
              bottom: 0,
              child: Center(
                child: _carouselButton(
                  Icons.chevron_left_rounded,
                  () => _goToPage(_currentPage - 1),
                ),
              ),
            ),
          if (widget.images.length > 1 &&
              _currentPage < widget.images.length - 1)
            Positioned(
              right: 8,
              top: 0,
              bottom: 0,
              child: Center(
                child: _carouselButton(
                  Icons.chevron_right_rounded,
                  () => _goToPage(_currentPage + 1),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _goToPage(int page) {
    _pageController.animateToPage(
      page,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  Widget _carouselButton(IconData icon, VoidCallback onPressed) => Material(
    color: Colors.black.withValues(alpha: .55),
    shape: const CircleBorder(),
    child: InkWell(
      customBorder: const CircleBorder(),
      onTap: onPressed,
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(icon, size: 24),
      ),
    ),
  );
}

bool isFlicksDramaVerticalRatio(double width, double height) =>
    width > 0 && height > 0 && ((width / height) - (9 / 16)).abs() <= 0.02;

bool isValidFlicksDramaDuration(double seconds) =>
    seconds >= 10 && seconds <= 180;

bool isValidFlicksDramaAdVideo(Duration duration, double aspectRatio) =>
    duration > Duration.zero &&
    duration <= const Duration(minutes: 3) &&
    aspectRatio > 0 &&
    aspectRatio < 1;

String flicksDramaEpisodeTitle(String title, int episodeNumber) {
  final normalized = title.trim();
  return normalized.isEmpty ? 'F-D EP.$episodeNumber' : normalized;
}

class FlicksDramaPlaylist {
  const FlicksDramaPlaylist({
    required this.id,
    required this.name,
    required this.description,
    required this.authorUid,
    required this.authorName,
    required this.coverImage,
    required this.firstEpisode,
    required this.episodeCount,
    required this.views,
    required this.adViews,
    required this.createdAt,
    this.episodes = const [],
    this.isDemo = false,
  });

  final String id;
  final String name;
  final String description;
  final String authorUid;
  final String authorName;
  final String coverImage;
  final Map<String, dynamic> firstEpisode;
  final int episodeCount;
  final int views;
  final int adViews;
  final DateTime? createdAt;
  final List<Map<String, dynamic>> episodes;
  final bool isDemo;
}

DateTime? _flicksDramaDate(Object? value) {
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  return null;
}

List<FlicksDramaPlaylist> _demoFlicksDramaPlaylists() {
  const definitions = [
    (
      id: 'demo-flicks-drama-hidden-letter',
      name: 'The Hidden Letter (Demo)',
      titles: [
        'The Missing Letter',
        'A Door Left Open',
        "The Stranger's Call",
        'The Hidden Photograph',
        'One Last Clue',
        'The Truth at Dawn',
      ],
    ),
    (
      id: 'demo-flicks-drama-midnight-promise',
      name: 'Midnight Promise (Demo)',
      titles: [
        'The Last Train',
        'A Familiar Face',
        'The Unexpected Message',
        'Two Promises',
        'Before Midnight',
        'A New Beginning',
      ],
    ),
  ];
  const videoFiles = [
    'videoplayback.mp4',
    'videoplayback%20(1).mp4',
    'videoplayback%20(2).mp4',
    'videoplayback%20(3).mp4',
    'videoplayback%20(4).mp4',
    'videoplayback%20(5).mp4',
  ];
  const durations = [49.86, 50.86, 19.71, 24.54, 48.55, 26.09];
  return definitions.map((definition) {
    final episodes = List<Map<String, dynamic>>.generate(
      definition.titles.length,
      (index) => {
        'id': 'demo-episode-${index + 1}',
        'episodeNumber': index + 1,
        'title': definition.titles[index],
        'video': 'https://viyou.in/${videoFiles[index]}',
        'duration': durations[index],
      },
    );
    return FlicksDramaPlaylist(
      id: definition.id,
      name: definition.name,
      description:
          'A six-episode sample playlist. Swipe horizontally to watch episodes and vertically to switch playlists.',
      authorUid: '',
      authorName: 'Viyou',
      coverImage: 'https://viyou.in/logo.png',
      firstEpisode: episodes.first,
      episodeCount: definition.titles.length,
      views: 0,
      adViews: 0,
      createdAt: DateTime.utc(2024),
      episodes: episodes,
      isDemo: true,
    );
  }).toList();
}

Future<List<FlicksDramaPlaylist>> loadFlicksDramaPlaylists({
  String? authorUid,
  bool includePrivate = false,
  bool includeDemos = false,
}) async {
  Query<Map<String, dynamic>> query = FirebaseFirestore.instance
      .collection('playlists')
      .where('type', isEqualTo: 'flicks-drama')
      .where('status', isEqualTo: 'published');
  if (authorUid != null) {
    query = query.where('authorUid', isEqualTo: authorUid);
  }
  if (!includePrivate) {
    query = query.where('visibility', isEqualTo: 'public');
  }
  final snapshot = await query.limit(30).get();
  final communityPlaylists = await Future.wait(
    snapshot.docs.map((document) async {
      final data = document.data();
      final firstEpisodeId = data['firstEpisodeId'];
      final DocumentSnapshot<Map<String, dynamic>>? firstEpisodeSnapshot;
      if (firstEpisodeId is String) {
        firstEpisodeSnapshot = await document.reference
            .collection('episodes')
            .doc(firstEpisodeId)
            .get();
      } else {
        final episodes = await document.reference
            .collection('episodes')
            .orderBy('episodeNumber')
            .limit(1)
            .get();
        firstEpisodeSnapshot = episodes.docs.isEmpty
            ? null
            : episodes.docs.first;
      }
      if (firstEpisodeSnapshot == null || !firstEpisodeSnapshot.exists) {
        return null;
      }
      final episodeData = firstEpisodeSnapshot.data();
      if (episodeData == null) return null;
      final views = data['flicksDramaViews'];
      final adViews = data['flicksDramaAdViews'];
      final firstEpisode = {'id': firstEpisodeSnapshot.id, ...episodeData};
      return FlicksDramaPlaylist(
        id: document.id,
        name: '${data['name'] ?? 'Flicks Drama'}',
        description: '${data['description'] ?? ''}',
        authorUid: '${data['authorUid'] ?? ''}',
        authorName: '${data['authorName'] ?? 'Viyou creator'}',
        coverImage: '${data['coverImage'] ?? ''}',
        firstEpisode: firstEpisode,
        episodeCount: (data['episodeCount'] as num?)?.toInt() ?? 0,
        views: views is num ? views.toInt() : 0,
        adViews: adViews is num ? adViews.toInt() : 0,
        createdAt: _flicksDramaDate(data['createdAt']),
        episodes: [firstEpisode],
      );
    }),
  );
  final playlists = communityPlaylists
      .whereType<FlicksDramaPlaylist>()
      .toList();
  if (includeDemos) playlists.insertAll(0, _demoFlicksDramaPlaylists());
  return playlists;
}

Future<void> _openDramaPlaylistEpisode(
  BuildContext context,
  String playlistId, {
  int? episodeNumber,
}) async {
  try {
    final playlistSnapshot = await FirebaseFirestore.instance
        .collection('playlists')
        .doc(playlistId)
        .get();
    if (!playlistSnapshot.exists) return;
    final data = playlistSnapshot.data() ?? const <String, dynamic>{};
    final episodes = await playlistSnapshot.reference
        .collection('episodes')
        .orderBy('episodeNumber')
        .limit(1)
        .get();
    if (episodes.docs.isEmpty) return;
    final firstEpisode = {
      'id': episodes.docs.first.id,
      ...episodes.docs.first.data(),
    };
    final views = data['flicksDramaViews'];
    final playlist = FlicksDramaPlaylist(
      id: playlistSnapshot.id,
      name: '${data['name'] ?? 'Flicks Drama'}',
      description: '${data['description'] ?? ''}',
      authorUid: '${data['authorUid'] ?? ''}',
      authorName: '${data['authorName'] ?? 'Viyou creator'}',
      coverImage: '${data['coverImage'] ?? ''}',
      firstEpisode: firstEpisode,
      episodeCount:
          (data['episodeCount'] as num?)?.toInt() ?? episodes.docs.length,
      views: views is num ? views.toInt() : 0,
      adViews: (data['flicksDramaAdViews'] as num?)?.toInt() ?? 0,
      createdAt: _flicksDramaDate(data['createdAt']),
    );
    if (!context.mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ViyouFlicksDramaPage(
          playlists: [playlist],
          initialPlaylistId: playlistId,
          initialEpisodeNumber: episodeNumber,
        ),
      ),
    );
  } on FirebaseException catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not open Flicks Drama: ${error.message}'),
        ),
      );
    }
  }
}

class FlicksDramaPlaylistCard extends StatelessWidget {
  const FlicksDramaPlaylistCard({
    required this.playlist,
    required this.onTap,
    super.key,
  });

  final FlicksDramaPlaylist playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final episodeTitle = '${playlist.firstEpisode['title'] ?? 'F-D EP.1'}';
    return Card(
      clipBehavior: Clip.antiAlias,
      color: const Color(0xff171717),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.network(
                    playlist.coverImage,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        Image.asset('assets/viyou_logo.png', fit: BoxFit.cover),
                  ),
                  const Positioned(
                    right: 8,
                    bottom: 8,
                    child: Icon(
                      Icons.play_circle_fill_rounded,
                      size: 28,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 8, 9, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    episodeTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Colors.grey[500], fontSize: 11),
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

class ViyouFlicksDramaPage extends StatelessWidget {
  const ViyouFlicksDramaPage({
    required this.playlists,
    required this.initialPlaylistId,
    this.initialEpisodeNumber,
    super.key,
  });

  final List<FlicksDramaPlaylist> playlists;
  final String initialPlaylistId;
  final int? initialEpisodeNumber;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Flicks Drama')),
    body: SafeArea(
      child: FlicksDramaFeed(
        playlists: playlists,
        initialPlaylistId: initialPlaylistId,
        initialEpisodeNumber: initialEpisodeNumber,
      ),
    ),
  );
}

class FlicksDramaFeed extends StatefulWidget {
  const FlicksDramaFeed({
    required this.playlists,
    this.initialPlaylistId,
    this.initialEpisodeNumber,
    super.key,
  });

  final List<FlicksDramaPlaylist> playlists;
  final String? initialPlaylistId;
  final int? initialEpisodeNumber;

  @override
  State<FlicksDramaFeed> createState() => _FlicksDramaFeedState();
}

class _FlicksDramaFeedState extends State<FlicksDramaFeed> {
  late final PageController _playlistController;
  late int _currentPlaylist;
  bool _adScrollLocked = false;
  bool _isPinching = false;

  @override
  void initState() {
    super.initState();
    final selectedIndex = widget.playlists.indexWhere(
      (playlist) => playlist.id == widget.initialPlaylistId,
    );
    _currentPlaylist = selectedIndex < 0 ? 0 : selectedIndex;
    _playlistController = PageController(initialPage: _currentPlaylist);
  }

  @override
  void dispose() {
    _playlistController.dispose();
    super.dispose();
  }

  void _onPinchChanged(int index, bool isPinching) {
    if (index != _currentPlaylist || _isPinching == isPinching) return;
    setState(() => _isPinching = isPinching);
    if (!isPinching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _playlistController.hasClients) {
          _playlistController.jumpToPage(_currentPlaylist);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) => PageView.builder(
    controller: _playlistController,
    scrollDirection: Axis.vertical,
    physics: _adScrollLocked || _isPinching
        ? const NeverScrollableScrollPhysics()
        : const PageScrollPhysics(),
    itemCount: widget.playlists.length,
    onPageChanged: (index) => setState(() {
      _currentPlaylist = index;
      _adScrollLocked = false;
      _isPinching = false;
    }),
    itemBuilder: (context, index) => _FlicksDramaPlaylistView(
      key: ValueKey(widget.playlists[index].id),
      playlist: widget.playlists[index],
      isActive: index == _currentPlaylist,
      initialEpisodeNumber: index == _currentPlaylist
          ? widget.initialEpisodeNumber
          : null,
      onPinchChanged: (isPinching) => _onPinchChanged(index, isPinching),
      onAdLockChanged: (locked) {
        if (index == _currentPlaylist && mounted && locked != _adScrollLocked) {
          setState(() => _adScrollLocked = locked);
        }
      },
    ),
  );
}

class _DramaFeedItem {
  const _DramaFeedItem.episode(this.data) : ad = null;
  const _DramaFeedItem.ad(this.ad) : data = null;

  final Map<String, dynamic>? data;
  final Map<String, dynamic>? ad;
  bool get isAd => ad != null;
}

class _FlicksGestureSurface extends StatefulWidget {
  const _FlicksGestureSurface({
    required this.child,
    this.onTap,
    this.onDoubleTap,
    this.onHorizontalSwipe,
    this.onPinchOut,
    this.onPointerCountChanged,
    this.onEdgeSpeedChanged,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final ValueChanged<int>? onHorizontalSwipe;
  final VoidCallback? onPinchOut;
  final ValueChanged<bool>? onPointerCountChanged;
  final ValueChanged<bool>? onEdgeSpeedChanged;

  @override
  State<_FlicksGestureSurface> createState() => _FlicksGestureSurfaceState();
}

class _FlicksGestureSurfaceState extends State<_FlicksGestureSurface> {
  static const double _edgeWidth = 12;
  static const Duration _edgeHoldDelay = Duration(milliseconds: 220);

  final Map<int, Offset> _touches = <int, Offset>{};
  Timer? _edgeHoldTimer;
  int? _edgePointer;
  Offset? _edgePointerStart;
  double _initialPinchDistance = 0;
  bool _pinchTriggered = false;
  bool _multiTouchActive = false;
  bool _edgeSpeedActive = false;
  double _horizontalDragDistance = 0;

  double _distanceBetweenTouches() {
    if (_touches.length != 2) return 0;
    final points = _touches.values.toList(growable: false);
    return (points[1] - points[0]).distance;
  }

  void _onPointerDown(PointerDownEvent event, double width) {
    if (event.kind != PointerDeviceKind.touch) return;
    _touches[event.pointer] = event.localPosition;
    if (_touches.length == 2) {
      _cancelEdgeHold();
      _initialPinchDistance = _distanceBetweenTouches();
      _pinchTriggered = false;
      if (!_multiTouchActive) {
        _multiTouchActive = true;
        widget.onPointerCountChanged?.call(true);
      }
      return;
    }
    if (_touches.length != 1 ||
        (event.localPosition.dx > _edgeWidth &&
            width - event.localPosition.dx > _edgeWidth)) {
      return;
    }
    _edgePointer = event.pointer;
    _edgePointerStart = event.localPosition;
    _edgeHoldTimer = Timer(_edgeHoldDelay, () {
      if (!mounted ||
          !_touches.containsKey(event.pointer) ||
          _touches.length != 1) {
        return;
      }
      _edgeSpeedActive = true;
      widget.onEdgeSpeedChanged?.call(true);
    });
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_touches.containsKey(event.pointer)) return;
    _touches[event.pointer] = event.localPosition;
    if (_edgePointer == event.pointer &&
        _edgePointerStart != null &&
        (event.localPosition - _edgePointerStart!).distance > 8) {
      _cancelEdgeHold();
    }
    if (_initialPinchDistance <= 0 || _touches.length != 2 || _pinchTriggered) {
      return;
    }
    final distance = _distanceBetweenTouches();
    if (distance - _initialPinchDistance <
        (_initialPinchDistance * 0.12).clamp(20, double.infinity)) {
      return;
    }
    _pinchTriggered = true;
    widget.onPinchOut?.call();
  }

  void _onPointerEnd(PointerEvent event) {
    if (!_touches.containsKey(event.pointer)) return;
    if (_edgePointer == event.pointer) _cancelEdgeHold();
    _touches.remove(event.pointer);
    if (_touches.length < 2 && _multiTouchActive) {
      _multiTouchActive = false;
      _initialPinchDistance = 0;
      _pinchTriggered = false;
      widget.onPointerCountChanged?.call(false);
    }
  }

  void _onHorizontalDragEnd(DragEndDetails details) {
    final distance = _horizontalDragDistance;
    _horizontalDragDistance = 0;
    if (widget.onHorizontalSwipe == null) return;
    if (distance.abs() >= 55) {
      widget.onHorizontalSwipe!(distance < 0 ? 1 : -1);
      return;
    }
    final velocity = details.primaryVelocity ?? 0;
    if (velocity.abs() >= 250) {
      widget.onHorizontalSwipe!(velocity < 0 ? 1 : -1);
    }
  }

  void _cancelEdgeHold() {
    _edgeHoldTimer?.cancel();
    _edgeHoldTimer = null;
    _edgePointer = null;
    _edgePointerStart = null;
    if (_edgeSpeedActive) {
      _edgeSpeedActive = false;
      widget.onEdgeSpeedChanged?.call(false);
    }
  }

  @override
  void dispose() {
    _edgeHoldTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth.isFinite
          ? constraints.maxWidth
          : MediaQuery.sizeOf(context).width;
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) => _onPointerDown(event, width),
        onPointerMove: _onPointerMove,
        onPointerUp: _onPointerEnd,
        onPointerCancel: _onPointerEnd,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onDoubleTap: widget.onDoubleTap,
          onHorizontalDragStart: widget.onHorizontalSwipe == null
              ? null
              : (_) => _horizontalDragDistance = 0,
          onHorizontalDragUpdate: widget.onHorizontalSwipe == null
              ? null
              : (details) => _horizontalDragDistance += details.delta.dx,
          onHorizontalDragEnd: widget.onHorizontalSwipe == null
              ? null
              : _onHorizontalDragEnd,
          child: widget.child,
        ),
      );
    },
  );
}

class _FlicksDramaPlaylistView extends StatefulWidget {
  const _FlicksDramaPlaylistView({
    required this.playlist,
    required this.isActive,
    required this.onAdLockChanged,
    required this.onPinchChanged,
    this.initialEpisodeNumber,
    super.key,
  });

  final FlicksDramaPlaylist playlist;
  final bool isActive;
  final ValueChanged<bool> onAdLockChanged;
  final ValueChanged<bool> onPinchChanged;
  final int? initialEpisodeNumber;

  @override
  State<_FlicksDramaPlaylistView> createState() =>
      _FlicksDramaPlaylistViewState();
}

class _FlicksDramaPlaylistViewState extends State<_FlicksDramaPlaylistView> {
  Future<List<_DramaFeedItem>>? _itemsFuture;

  @override
  void initState() {
    super.initState();
    if (widget.isActive) _itemsFuture = _loadItems();
  }

  @override
  void didUpdateWidget(covariant _FlicksDramaPlaylistView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      _itemsFuture ??= _loadItems();
    }
    if (!widget.isActive && oldWidget.isActive) {
      widget.onAdLockChanged(false);
    }
  }

  Future<List<_DramaFeedItem>> _loadItems() async {
    final playlist = widget.playlist;
    final List<Map<String, dynamic>> episodes;
    if (playlist.isDemo) {
      episodes = playlist.episodes;
    } else {
      final snapshot = await FirebaseFirestore.instance
          .collection('playlists')
          .doc(playlist.id)
          .collection('episodes')
          .orderBy('episodeNumber')
          .get();
      episodes = snapshot.docs
          .map((episode) => {'id': episode.id, ...episode.data()})
          .toList();
    }
    if (episodes.isEmpty) return const [];

    final user = FirebaseAuth.instance.currentUser;
    final activeAds = <Map<String, dynamic>>[];
    if (user != null && !playlist.isDemo) {
      final ads = await FirebaseFirestore.instance
          .collection('promotions')
          .where('type', isEqualTo: 'flicks_drama_ad')
          .where('status', isEqualTo: 'approved')
          .get();
      activeAds.addAll(
        ads.docs.map((doc) => {'id': doc.id, ...doc.data()}).where((ad) {
          final media = ad['mediaData'];
          final served = (ad['impressions_served'] as num?)?.toInt() ?? 0;
          final goal = (ad['impressions_goal'] as num?)?.toInt() ?? 0;
          return media is String && media.trim().isNotEmpty && goal > served;
        }),
      );
    }
    final items = <_DramaFeedItem>[];
    for (var index = 0; index < episodes.length; index++) {
      items.add(_DramaFeedItem.episode(episodes[index]));
      if (!playlist.isDemo &&
          (index + 1) % 3 == 0 &&
          index < episodes.length - 1 &&
          activeAds.isNotEmpty) {
        items.add(
          _DramaFeedItem.ad(activeAds[(index ~/ 3) % activeAds.length]),
        );
      }
    }
    return items;
  }

  Widget _playlistPlaceholder() => Stack(
    fit: StackFit.expand,
    children: [
      Image.network(
        widget.playlist.coverImage,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => const ColoredBox(
          color: Color(0xff171717),
          child: Icon(Icons.video_library_rounded, size: 56),
        ),
      ),
      ColoredBox(color: Colors.black.withValues(alpha: 0.3)),
      Center(
        child: Text(
          widget.playlist.name,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (!widget.isActive) return _playlistPlaceholder();
    final future = _itemsFuture ??= _loadItems();
    return FutureBuilder<List<_DramaFeedItem>>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text('Unable to load this playlist: ${snapshot.error}'),
            ),
          );
        }
        final items = snapshot.data ?? const <_DramaFeedItem>[];
        if (items.isEmpty) {
          return const Center(child: Text('This playlist has no episodes yet'));
        }
        return _FlicksDramaEpisodePager(
          key: ValueKey('${widget.playlist.id}_episodes'),
          playlist: widget.playlist,
          items: items,
          onAdLockChanged: widget.onAdLockChanged,
          onPinchChanged: widget.onPinchChanged,
          initialEpisodeNumber: widget.initialEpisodeNumber,
        );
      },
    );
  }
}

class _FlicksDramaEpisodePager extends StatefulWidget {
  const _FlicksDramaEpisodePager({
    required this.playlist,
    required this.items,
    required this.onAdLockChanged,
    required this.onPinchChanged,
    this.initialEpisodeNumber,
    super.key,
  });

  final FlicksDramaPlaylist playlist;
  final List<_DramaFeedItem> items;
  final ValueChanged<bool> onAdLockChanged;
  final ValueChanged<bool> onPinchChanged;
  final int? initialEpisodeNumber;

  @override
  State<_FlicksDramaEpisodePager> createState() =>
      _FlicksDramaEpisodePagerState();
}

class _FlicksDramaEpisodePagerState extends State<_FlicksDramaEpisodePager> {
  late final PageController _episodeController;
  final FocusNode _playerFocusNode = FocusNode(debugLabel: 'Flicks Drama');
  int _currentIndex = 0;
  VideoPlayerController? _videoController;
  bool _adSkipAvailable = false;
  int _adSkipCountdown = 5;
  bool _isPlaying = false;
  bool _viewCounted = false;
  bool _adImpressionCounted = false;
  bool _adImpressionPending = false;
  Duration? _adImpressionLastAttemptPosition;
  String? _mediaError;
  bool _controlsHidden = false;
  bool _isPinching = false;
  bool _showHeart = false;
  bool _edgeSpeedHeld = false;
  bool _keyboardSpeedHeld = false;
  bool _speedBoosted = false;
  DateTime? _pinchSwipeSuppressedUntil;
  Timer? _heartTimer;

  _DramaFeedItem get _currentItem => widget.items[_currentIndex];
  bool get _isLocked => _currentItem.isAd && !_adSkipAvailable;
  Map<String, dynamic>? get _currentEpisode => _currentItem.data;
  List<String> get _currentEpisodeLikes {
    final likes = _currentEpisode?['likes'];
    return likes is List ? likes.whereType<String>().toList() : const [];
  }

  bool get _currentUserLikedEpisode {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    return uid != null && _currentEpisodeLikes.contains(uid);
  }

  int get _currentEpisodeLikeCount {
    final likes = _currentEpisode?['likes'];
    if (likes is List) return likes.length;
    return likes is num ? likes.toInt() : 0;
  }

  @override
  void initState() {
    super.initState();
    final requestedEpisode = widget.initialEpisodeNumber;
    final requestedIndex = requestedEpisode == null
        ? -1
        : widget.items.indexWhere(
            (item) => item.data?['episodeNumber'] == requestedEpisode,
          );
    _currentIndex = requestedIndex < 0 ? 0 : requestedIndex;
    _episodeController = PageController(initialPage: _currentIndex);
    _playerFocusNode.addListener(_onPlayerFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _playerFocusNode.requestFocus();
    });
    _loadCurrentItem();
  }

  @override
  void dispose() {
    _heartTimer?.cancel();
    _playerFocusNode.removeListener(_onPlayerFocusChanged);
    _playerFocusNode.dispose();
    _episodeController.dispose();
    _videoController?.removeListener(_onVideoChanged);
    _videoController?.dispose();
    super.dispose();
  }

  void _onPlayerFocusChanged() {
    if (_playerFocusNode.hasFocus || !_keyboardSpeedHeld) return;
    _keyboardSpeedHeld = false;
    unawaited(_syncPlaybackSpeed());
  }

  KeyEventResult _handlePlayerKeyEvent(FocusNode node, KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.keyH && event is KeyDownEvent) {
      setState(() => _controlsHidden = !_controlsHidden);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyS) {
      if (event is KeyDownEvent && !_keyboardSpeedHeld) {
        _keyboardSpeedHeld = true;
        unawaited(_syncPlaybackSpeed());
        return KeyEventResult.handled;
      }
      if (event is KeyUpEvent && _keyboardSpeedHeld) {
        _keyboardSpeedHeld = false;
        unawaited(_syncPlaybackSpeed());
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _onPointerCountChanged(bool isPinching) {
    if (_isPinching == isPinching) return;
    setState(() => _isPinching = isPinching);
    widget.onPinchChanged(isPinching);
    if (!isPinching) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _episodeController.hasClients) {
          _episodeController.jumpToPage(_currentIndex);
        }
      });
    }
  }

  void _toggleControlsVisibility() {
    if (!mounted) return;
    _pinchSwipeSuppressedUntil = DateTime.now().add(
      const Duration(milliseconds: 250),
    );
    setState(() => _controlsHidden = !_controlsHidden);
  }

  Future<void> _syncPlaybackSpeed() async {
    final shouldBoost = _edgeSpeedHeld || _keyboardSpeedHeld;
    if (shouldBoost == _speedBoosted) return;
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      await controller.setPlaybackSpeed(shouldBoost ? 2 : 1);
      if (!mounted || !identical(controller, _videoController)) return;
      setState(() => _speedBoosted = shouldBoost);
      if ((_edgeSpeedHeld || _keyboardSpeedHeld) != shouldBoost) {
        unawaited(_syncPlaybackSpeed());
      }
    } catch (error) {
      if (mounted) {
        _showMessage(context, 'Could not change playback speed: $error');
      }
    }
  }

  void _onEdgeSpeedChanged(bool isActive) {
    _edgeSpeedHeld = isActive;
    unawaited(_syncPlaybackSpeed());
  }

  void _onDoubleTap() {
    if (!_currentItem.isAd && !_currentUserLikedEpisode) {
      unawaited(_toggleDramaLike(onlyLike: true));
    }
    _heartTimer?.cancel();
    setState(() => _showHeart = true);
    _heartTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _showHeart = false);
    });
  }

  Future<void> _toggleDramaLike({bool onlyLike = false}) async {
    final episode = _currentEpisode;
    if (episode == null) return;
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showMessage(context, 'Log in to like this episode.');
      return;
    }
    final likes = _currentEpisodeLikes;
    final wasLiked = likes.contains(user.uid);
    if (onlyLike && wasLiked) return;
    final episodeId = '${episode['id'] ?? ''}';
    if (!widget.playlist.isDemo && episodeId.isEmpty) {
      _showMessage(context, 'This episode is unavailable.');
      return;
    }
    episode['likes'] = wasLiked
        ? likes.where((uid) => uid != user.uid).toList()
        : [...likes, user.uid];
    setState(() {});
    if (widget.playlist.isDemo) return;
    try {
      await FirebaseFirestore.instance
          .collection('playlists')
          .doc(widget.playlist.id)
          .collection('episodes')
          .doc(episodeId)
          .update({
            'likes': wasLiked
                ? FieldValue.arrayRemove([user.uid])
                : FieldValue.arrayUnion([user.uid]),
          });
    } on FirebaseException catch (error) {
      episode['likes'] = likes;
      if (mounted) {
        setState(() {});
        _showMessage(context, 'Unable to update your like: ${error.message}');
      }
    }
  }

  Future<void> _openEpisodeList() async {
    final controller = _videoController;
    final previousIndex = _currentIndex;
    final episodes = widget.items
        .where((item) => !item.isAd)
        .map((item) => item.data!)
        .toList();
    await controller?.pause();
    if (!mounted) return;
    final selectedId = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                'Episodes',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
            ...episodes.map((episode) {
              final episodeNumber = episode['episodeNumber'] ?? '';
              final episodeId = '${episode['id'] ?? ''}';
              final isCurrent = episodeId == '${_currentEpisode?['id'] ?? ''}';
              return ListTile(
                leading: Icon(
                  isCurrent
                      ? Icons.play_circle_fill_rounded
                      : Icons.play_circle_outline_rounded,
                  color: isCurrent ? const Color(0xfff59e0b) : null,
                ),
                title: Text(
                  'Episode $episodeNumber · ${episode['title'] ?? 'F-D EP.$episodeNumber'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                selected: isCurrent,
                onTap: () => Navigator.pop(sheetContext, episodeId),
              );
            }),
          ],
        ),
      ),
    );
    if (!mounted) return;
    var shouldResume = true;
    if (selectedId != null && selectedId != '${_currentEpisode?['id'] ?? ''}') {
      if (_isLocked) {
        _showMessage(
          context,
          'Finish watching the ad before changing episodes.',
        );
      } else {
        final targetIndex = widget.items.indexWhere(
          (item) => item.data?['id'] == selectedId,
        );
        if (targetIndex >= 0) {
          _moveTo(targetIndex - _currentIndex);
          shouldResume = false;
        }
      }
    }
    if (shouldResume &&
        _currentIndex == previousIndex &&
        identical(controller, _videoController) &&
        controller != null &&
        controller.value.isInitialized) {
      await controller.play();
    }
  }

  String? _mediaUrl(_DramaFeedItem item) {
    if (item.isAd) {
      final media = item.ad?['mediaData'];
      return media is String && media.startsWith('http') ? media : null;
    }
    final video = item.data?['video'];
    return video is String && video.startsWith('http') ? video : null;
  }

  Future<void> _loadCurrentItem() async {
    final previousController = _videoController;
    if (previousController != null &&
        _speedBoosted &&
        previousController.value.isInitialized) {
      try {
        await previousController.setPlaybackSpeed(1);
      } catch (error) {
        debugPrint('Could not reset Flicks Drama playback speed: $error');
      }
    }
    _edgeSpeedHeld = false;
    _keyboardSpeedHeld = false;
    _speedBoosted = false;
    _heartTimer?.cancel();
    _controlsHidden = false;
    _showHeart = false;
    previousController?.removeListener(_onVideoChanged);
    previousController?.dispose();
    final item = _currentItem;
    final ad = item.ad;
    final skipAfter = (ad?['skipAfter'] as num?)?.toInt() == 10 ? 10 : 5;
    _adSkipAvailable = false;
    _adSkipCountdown = skipAfter;
    _adImpressionCounted = false;
    _adImpressionPending = false;
    _adImpressionLastAttemptPosition = null;
    _mediaError = null;
    _isPlaying = false;
    widget.onAdLockChanged(item.isAd);
    if (mounted) setState(() {});

    final url = _mediaUrl(item);
    if (url == null) {
      if (mounted) {
        setState(() {
          _mediaError = 'This video is not available.';
          if (item.isAd) _adSkipAvailable = true;
        });
      }
      if (item.isAd) widget.onAdLockChanged(false);
      return;
    }
    final controller = VideoPlayerController.networkUrl(Uri.parse(url));
    _videoController = controller;
    controller.addListener(_onVideoChanged);
    try {
      await controller.initialize();
      if (!mounted || !identical(controller, _videoController)) return;
      await controller.setLooping(false);
      await controller.play();
      await _syncPlaybackSpeed();
      _onVideoChanged();
      if (item.isAd && skipAfter <= 0) _setAdSkipAvailable();
    } catch (error) {
      if (!mounted || !identical(controller, _videoController)) return;
      setState(() {
        _mediaError = 'Could not play this video: $error';
        if (item.isAd) _adSkipAvailable = true;
      });
      if (item.isAd) widget.onAdLockChanged(false);
    }
  }

  void _onVideoChanged() {
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized || !mounted) {
      return;
    }
    final item = _currentItem;
    if (_isPlaying != controller.value.isPlaying) {
      setState(() => _isPlaying = controller.value.isPlaying);
    }
    if (item.isAd) {
      final skipAfter = (item.ad?['skipAfter'] as num?)?.toInt() == 10 ? 10 : 5;
      final remaining = (skipAfter - controller.value.position.inSeconds).clamp(
        0,
        skipAfter,
      );
      if (remaining != _adSkipCountdown) {
        setState(() => _adSkipCountdown = remaining);
      }
      if (controller.value.position.inSeconds >= skipAfter &&
          !_adSkipAvailable) {
        _setAdSkipAvailable();
      }
      if (controller.value.isCompleted) {
        if (!_adSkipAvailable) _setAdSkipAvailable();
        _moveTo(1, force: true);
      }
      if (!_adImpressionCounted &&
          !_adImpressionPending &&
          controller.value.isPlaying &&
          controller.value.position >= const Duration(seconds: 5)) {
        _recordDramaAdImpression(item.ad!);
      }
    } else {
      if (!_viewCounted && controller.value.position.inSeconds >= 5) {
        _recordDramaEpisodeView(item.data!);
      }
    }
  }

  void _setAdSkipAvailable() {
    if (_adSkipAvailable) return;
    setState(() => _adSkipAvailable = true);
    widget.onAdLockChanged(false);
  }

  void _recordDramaEpisodeView(Map<String, dynamic> episode) {
    _viewCounted = true;
    if (widget.playlist.isDemo) return;
    final episodeId = '${episode['id'] ?? ''}';
    if (episodeId.isEmpty) return;
    unawaited(() async {
      try {
        final firestore = FirebaseFirestore.instance;
        final playlistRef = firestore
            .collection('playlists')
            .doc(widget.playlist.id);
        final episodeRef = playlistRef.collection('episodes').doc(episodeId);
        await firestore.runTransaction((transaction) async {
          final playlistSnapshot = await transaction.get(playlistRef);
          final episodeSnapshot = await transaction.get(episodeRef);
          if (!playlistSnapshot.exists || !episodeSnapshot.exists) return;
          transaction.update(playlistRef, {
            'flicksDramaViews': FieldValue.increment(1),
          });
          transaction.update(episodeRef, {'views': FieldValue.increment(1)});
          final creatorUid =
              '${episodeSnapshot.data()?['authorUid'] ?? playlistSnapshot.data()?['authorUid'] ?? ''}';
          if (creatorUid.isNotEmpty) {
            transaction.set(firestore.collection('creatorViewEvents').doc(), {
              'creatorUid': creatorUid,
              'contentId': episodeId,
              'contentType': 'drama',
              'playlistId': widget.playlist.id,
              'viewedAt': FieldValue.serverTimestamp(),
            });
          }
        });
      } on FirebaseException catch (error) {
        debugPrint('Could not record Flicks Drama view: ${error.message}');
      }
    }());
  }

  void _recordDramaAdImpression(Map<String, dynamic> ad) {
    final promotionId = '${ad['id'] ?? ''}';
    if (promotionId.isEmpty || _adImpressionPending) return;
    final controller = _videoController;
    if (controller == null) return;
    final position = controller.value.position;
    final lastAttempt = _adImpressionLastAttemptPosition;
    if (lastAttempt != null &&
        position - lastAttempt < const Duration(seconds: 1)) {
      return;
    }
    _adImpressionLastAttemptPosition = position;
    _adImpressionPending = true;
    unawaited(() async {
      try {
        final firestore = FirebaseFirestore.instance;
        final promotionRef = firestore
            .collection('promotions')
            .doc(promotionId);
        final playlistRef = firestore
            .collection('playlists')
            .doc(widget.playlist.id);
        await firestore.runTransaction<bool>((transaction) async {
          final promotionSnapshot = await transaction.get(promotionRef);
          final playlistSnapshot = await transaction.get(playlistRef);
          if (!promotionSnapshot.exists || !playlistSnapshot.exists) {
            return false;
          }
          final promotion = promotionSnapshot.data()!;
          final served =
              (promotion['impressions_served'] as num?)?.toInt() ?? 0;
          final goal = (promotion['impressions_goal'] as num?)?.toInt() ?? 0;
          if (promotion['status'] != 'approved' ||
              promotion['type'] != 'flicks_drama_ad' ||
              (goal > 0 && served >= goal)) {
            return false;
          }
          final rate =
              (promotion['ratePerThousand'] as num?)?.toDouble() ??
              ((promotion['skipAfter'] as num?)?.toInt() == 10 ? 400 : 300);
          transaction.update(promotionRef, {
            'impressions_served': served + 1,
            if (goal > 0 && served + 1 >= goal) 'status': 'expired',
          });
          transaction.update(playlistRef, {
            'flicksDramaAdViews': FieldValue.increment(1),
            'flicksDramaAdRevenue': FieldValue.increment(rate / 1000),
          });
          return true;
        });
        if (_currentItem.ad?['id'] == promotionId) {
          _adImpressionCounted = true;
        }
      } on FirebaseException catch (error) {
        debugPrint('Could not record Flicks Drama ad view: ${error.message}');
      } finally {
        if (_currentItem.ad?['id'] == promotionId) {
          _adImpressionPending = false;
        }
      }
    }());
  }

  void _moveTo(int direction, {bool force = false}) {
    if (_isLocked && !force) return;
    final nextIndex = _currentIndex + direction;
    if (nextIndex < 0 || nextIndex >= widget.items.length) return;
    _episodeController.animateToPage(
      nextIndex,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  void _onPageChanged(int index) {
    if (_isPinching) {
      if (index != _currentIndex) _episodeController.jumpToPage(_currentIndex);
      return;
    }
    if (_isLocked) return;
    setState(() {
      _currentIndex = index;
      _viewCounted = false;
      _mediaError = null;
      _controlsHidden = false;
    });
    unawaited(_loadCurrentItem());
  }

  Future<void> _reportEpisode() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showMessage(context, 'Please login to report this episode');
      return;
    }
    if (widget.playlist.isDemo) {
      _showMessage(context, 'Demo episodes cannot be reported');
      return;
    }
    final reasons = [
      'Sexual content',
      'Violent or repulsive content',
      'Hateful or abusive content',
      'Harmful or dangerous acts',
      'Spam or misleading',
      'Infringes my rights',
      'Other',
    ];
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Report episode'),
        children: reasons
            .map(
              (reason) => SimpleDialogOption(
                onPressed: () => Navigator.pop(dialogContext, reason),
                child: Text(reason),
              ),
            )
            .toList(),
      ),
    );
    if (!mounted || selected == null) return;
    var reason = selected;
    if (selected == 'Other') {
      if (!mounted) return;
      final controller = TextEditingController();
      reason =
          await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Tell us what is wrong'),
              content: TextField(
                controller: controller,
                autofocus: true,
                maxLines: 3,
                decoration: const InputDecoration(hintText: 'Your reason'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () =>
                      Navigator.pop(dialogContext, controller.text.trim()),
                  child: const Text('Submit'),
                ),
              ],
            ),
          ) ??
          '';
      controller.dispose();
    }
    if (reason.trim().isEmpty) return;
    final episodeId = '${_currentItem.data?['id'] ?? ''}';
    try {
      await FirebaseFirestore.instance.collection('reports').add({
        'contentType': 'flicks-drama-episode',
        'playlistId': widget.playlist.id,
        'episodeId': episodeId,
        'contentId': episodeId,
        'reporterUid': user.uid,
        'reason': reason.trim(),
        'date': DateTime.now().toIso8601String(),
      });
      if (mounted) _showMessage(context, 'Report submitted for review');
    } on FirebaseException catch (error) {
      if (mounted) _showMessage(context, 'Report failed: ${error.message}');
    }
  }

  Future<void> _submitCopyrightClaim() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showMessage(context, 'Please login to submit a copyright claim');
      return;
    }
    if (widget.playlist.isDemo) {
      _showMessage(context, 'Demo episodes cannot receive copyright claims');
      return;
    }
    final controller = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Copyright claim'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Reason or region',
            hintText: "It's my content...",
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Submit claim'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (reason == null || reason.trim().isEmpty) return;
    final episodeId = '${_currentItem.data?['id'] ?? ''}';
    try {
      await FirebaseFirestore.instance.collection('copyright_claims').add({
        'contentType': 'flicks-drama',
        'playlistId': widget.playlist.id,
        'episodeId': episodeId,
        'contentId': episodeId,
        'claimerUid': user.uid,
        'reason': reason.trim(),
        'date': DateTime.now().toIso8601String(),
      });
      if (mounted) _showMessage(context, 'Copyright claim submitted');
    } on FirebaseException catch (error) {
      if (mounted) _showMessage(context, 'Claim failed: ${error.message}');
    }
  }

  void _showMessage(BuildContext context, String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _videoSurface() {
    final controller = _videoController;
    if (_mediaError != null) {
      return Center(child: Text(_mediaError!));
    }
    if (controller == null || !controller.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    final size = controller.value.size;
    return FittedBox(
      fit: BoxFit.cover,
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: VideoPlayer(controller),
      ),
    );
  }

  void _toggleDramaPlayback() {
    final controller = _videoController;
    if (controller == null || !controller.value.isInitialized) return;
    if (controller.value.isPlaying) {
      unawaited(controller.pause());
    } else {
      unawaited(controller.play());
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = _currentItem;
    final episode = item.data ?? const <String, dynamic>{};
    final ad = item.ad ?? const <String, dynamic>{};
    final episodeNumber = episode['episodeNumber'] ?? _currentIndex + 1;
    final title = item.isAd
        ? '${ad['title'] ?? 'Sponsored video'}'
        : '${episode['title'] ?? 'F-D EP.$episodeNumber'}';
    final skipAfter = (ad['skipAfter'] as num?)?.toInt() == 10 ? 10 : 5;
    final videoController = _videoController;
    return Focus(
      focusNode: _playerFocusNode,
      onKeyEvent: _handlePlayerKeyEvent,
      child: _FlicksGestureSurface(
        onTap: _toggleDramaPlayback,
        onDoubleTap: _onDoubleTap,
        onHorizontalSwipe: (direction) {
          if (_isPinching ||
              (_pinchSwipeSuppressedUntil?.isAfter(DateTime.now()) ?? false)) {
            return;
          }
          _moveTo(direction);
        },
        onPinchOut: _toggleControlsVisibility,
        onPointerCountChanged: _onPointerCountChanged,
        onEdgeSpeedChanged: _onEdgeSpeedChanged,
        child: Stack(
          fit: StackFit.expand,
          children: [
            PageView.builder(
              controller: _episodeController,
              scrollDirection: Axis.horizontal,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: widget.items.length,
              onPageChanged: _onPageChanged,
              itemBuilder: (context, index) => const SizedBox.expand(),
            ),
            ColoredBox(
              color: Colors.black,
              child: Center(child: _videoSurface()),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x55000000),
                    Colors.transparent,
                    Color(0xdd000000),
                  ],
                  stops: [0, 0.38, 1],
                ),
              ),
            ),
            if (item.isAd && !_controlsHidden)
              Positioned(
                top: 16,
                left: 16,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    child: Text('Sponsored • Skip after ${skipAfter}s'),
                  ),
                ),
              ),
            if (!item.isAd && !_controlsHidden)
              Positioned(
                right: 12,
                bottom: 112,
                child: Column(
                  children: [
                    IconButton.filledTonal(
                      tooltip: _currentUserLikedEpisode
                          ? 'Unlike episode'
                          : 'Like episode',
                      onPressed: _toggleDramaLike,
                      icon: Icon(
                        _currentUserLikedEpisode
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        color: _currentUserLikedEpisode
                            ? const Color(0xffff0050)
                            : null,
                      ),
                    ),
                    Text(
                      '$_currentEpisodeLikeCount',
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    IconButton.filledTonal(
                      tooltip: 'Report episode',
                      onPressed: _reportEpisode,
                      icon: const Icon(Icons.flag_outlined),
                    ),
                    const SizedBox(height: 8),
                    IconButton.filledTonal(
                      tooltip: 'Submit copyright claim',
                      onPressed: _submitCopyrightClaim,
                      icon: const Icon(Icons.copyright_rounded),
                    ),
                  ],
                ),
              ),
            if (!_controlsHidden)
              Positioned(
                left: 14,
                right: item.isAd ? 14 : 72,
                bottom: 56,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!item.isAd) ...[
                      Text(
                        widget.playlist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                    ],
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (item.isAd && !_adSkipAvailable)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          'Please watch $skipAfter seconds to continue',
                        ),
                      ),
                    const SizedBox(height: 8),
                    if (item.isAd)
                      Align(
                        alignment: Alignment.centerRight,
                        child: FilledButton(
                          onPressed: _adSkipAvailable
                              ? () => _moveTo(1, force: true)
                              : null,
                          child: Text(
                            _adSkipAvailable
                                ? 'Skip Ad'
                                : 'Skip in ${_adSkipCountdown}s',
                          ),
                        ),
                      )
                    else
                      Text(
                        'Episode $episodeNumber of ${widget.playlist.episodeCount > 0 ? widget.playlist.episodeCount : widget.items.where((entry) => !entry.isAd).length}',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                  ],
                ),
              ),
            if (!_controlsHidden &&
                videoController != null &&
                videoController.value.isInitialized)
              Positioned(
                left: 10,
                right: 10,
                bottom: 42,
                child: VideoProgressIndicator(
                  videoController,
                  allowScrubbing: !item.isAd,
                  colors: const VideoProgressColors(
                    playedColor: Color(0xfff59e0b),
                    bufferedColor: Colors.white38,
                    backgroundColor: Colors.white24,
                  ),
                ),
              ),
            if (!_controlsHidden)
              Positioned(
                left: 12,
                bottom: 8,
                child: IconButton(
                  tooltip: 'Pause or play',
                  onPressed: _toggleDramaPlayback,
                  icon: Icon(
                    _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  ),
                ),
              ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton.filledTonal(
                tooltip: 'Episodes',
                onPressed: _openEpisodeList,
                icon: const Icon(Icons.format_list_bulleted_rounded),
              ),
            ),
            if (_showHeart)
              const Center(
                child: Icon(
                  Icons.favorite_rounded,
                  color: Color(0xffff0050),
                  size: 96,
                ),
              ),
            if (_speedBoosted)
              Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .72),
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    child: Text(
                      '2×',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DramaEpisodeDraft {
  _DramaEpisodeDraft() : titleController = TextEditingController();

  final TextEditingController titleController;
  XFile? video;
  VideoPlayerController? metadataController;
  double? durationSeconds;
  Size? videoSize;

  void dispose() {
    titleController.dispose();
    metadataController?.dispose();
  }
}

class ViyouCreatePage extends StatefulWidget {
  const ViyouCreatePage({super.key, this.onPublished});

  final VoidCallback? onPublished;

  @override
  State<ViyouCreatePage> createState() => _ViyouCreatePageState();
}

class _ViyouCreatePageState extends State<ViyouCreatePage> {
  final Map<String, TextEditingController> _tabTitleControllers = {
    'blog': TextEditingController(),
    'video': TextEditingController(),
    'flick': TextEditingController(),
  };
  final Map<String, TextEditingController> _tabDescriptionControllers = {
    'blog': TextEditingController(),
    'video': TextEditingController(),
    'flick': TextEditingController(),
  };
  final List<XFile> _selectedImages = <XFile>[];
  final Map<String, XFile?> _tabVideos = {'video': null, 'flick': null};
  final Map<String, XFile?> _tabThumbnails = {'video': null, 'flick': null};
  final Map<String, Uint8List?> _tabThumbnailBytes = {
    'video': null,
    'flick': null,
  };
  final Map<String, VideoPlayerController?> _tabVideoControllers = {
    'video': null,
    'flick': null,
  };
  final Map<String, double?> _tabVideoDurations = {
    'video': null,
    'flick': null,
  };
  final Map<String, double> _tabTrimStart = {'video': 0, 'flick': 0};
  final Map<String, double> _tabTrimEnd = {'video': 60, 'flick': 60};
  final TextEditingController _dramaPlaylistTitleController =
      TextEditingController();
  final TextEditingController _dramaPlaylistDescriptionController =
      TextEditingController();
  final List<_DramaEpisodeDraft> _dramaEpisodes = List.generate(
    5,
    (_) => _DramaEpisodeDraft(),
  );
  XFile? _dramaCoverImage;
  Uint8List? _dramaCoverBytes;
  String _category = 'Others';
  String _contentType = 'blog';
  String _linkedDramaSeriesId = '';
  late Future<List<QueryDocumentSnapshot<Map<String, dynamic>>>>
  _ownedDramaSeriesFuture;
  List<Uint8List> _imagePreviewBytes = <Uint8List>[];
  bool _uploading = false;

  TextEditingController get _titleController =>
      _tabTitleControllers[_contentType] ?? _tabTitleControllers['blog']!;
  TextEditingController get _descriptionController =>
      _tabDescriptionControllers[_contentType] ??
      _tabDescriptionControllers['blog']!;

  XFile? get _selectedVideo => _tabVideos[_contentType];
  XFile? get _selectedThumbnail => _tabThumbnails[_contentType];
  Uint8List? get _selectedThumbnailBytes => _tabThumbnailBytes[_contentType];
  VideoPlayerController? get _videoPreviewController =>
      _tabVideoControllers[_contentType];
  double? get _videoDurationSeconds => _tabVideoDurations[_contentType];
  double get _trimStart => _tabTrimStart[_contentType] ?? 0;
  double get _trimEnd => _tabTrimEnd[_contentType] ?? 60;

  set _selectedVideo(XFile? value) => _tabVideos[_contentType] = value;
  set _selectedThumbnail(XFile? value) => _tabThumbnails[_contentType] = value;
  set _thumbnailPreviewBytes(Uint8List? value) =>
      _tabThumbnailBytes[_contentType] = value;
  set _videoPreviewController(VideoPlayerController? value) =>
      _tabVideoControllers[_contentType] = value;
  set _videoDurationSeconds(double? value) =>
      _tabVideoDurations[_contentType] = value;
  set _trimStart(double value) => _tabTrimStart[_contentType] = value;
  set _trimEnd(double value) => _tabTrimEnd[_contentType] = value;

  static const int _blogTitleLimit = 100;
  static const int _blogDescriptionLimit = 10000;
  static const int _videoTitleLimit = 100;
  static const int _videoDescriptionLimit = 1000;
  static const int _blogImageMaxCount = 5;
  static const int _maxCompressedImageBytes = 100 * 1024;

  @override
  void initState() {
    super.initState();
    _ownedDramaSeriesFuture = _loadOwnedDramaSeries();
    _loadCreatorDefaultCategory();
  }

  Future<void> _loadCreatorDefaultCategory() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();
      final saved = snapshot.data()?['defaultContentCategory'];
      const categories = {
        'Entertainment',
        'Music',
        'Vlogs',
        'Gaming',
        'Education',
        'Sports',
        'News & Politics',
        'Science & Technology',
        'Comedy',
        'Travel & Events',
        'Fashion & Beauty',
        'Food',
        'Devotional',
        'Gym & Fitness',
        'Health',
        'Podcasts',
        'Others',
      };
      if (!mounted) return;
      setState(() {
        _category = saved is String && categories.contains(saved)
            ? saved
            : 'Others';
      });
    } on FirebaseException catch (error) {
      debugPrint('Could not load creator default category: ${error.message}');
    }
  }

  Future<List<QueryDocumentSnapshot<Map<String, dynamic>>>>
  _loadOwnedDramaSeries() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return const [];
    final snapshot = await FirebaseFirestore.instance
        .collection('playlists')
        .where('authorUid', isEqualTo: user.uid)
        .get();
    return snapshot.docs.where((document) {
      final data = document.data();
      return (data['type'] == 'flicks-drama' ||
              data['type'] == 'flicks-drama-building' ||
              data['category'] == 'Flicks Drama') &&
          data['visibility'] == 'public' &&
          (data['status'] == null ||
              data['status'] == 'published' ||
              data['status'] == 'building');
    }).toList();
  }

  Future<double> _maxVideoUploadSizeMb() async {
    final setting = _contentType == 'flick'
        ? 'maxFlickSizeMB'
        : 'maxVideoSizeMB';
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('settings')
          .doc('general')
          .get();
      final value = snapshot.data()?[setting];
      if (value is num && value > 0) return value.toDouble();
    } catch (_) {}
    return 1;
  }

  Future<Uint8List?> _compressImageToBytes(XFile file) async {
    final originalBytes = await file.readAsBytes();
    final decoded = img.decodeImage(originalBytes);
    if (decoded == null) return null;

    img.Image current = decoded;
    var quality = 90;

    while (true) {
      final encoded = img.encodeJpg(current, quality: quality);
      if (encoded.length <= _maxCompressedImageBytes) {
        return Uint8List.fromList(encoded);
      }

      if (current.width <= 400 || current.height <= 400) {
        final fallback = img.encodeJpg(current, quality: 15);
        return Uint8List.fromList(fallback);
      }

      current = img.copyResize(
        current,
        width: (current.width * 0.8).round(),
        height: (current.height * 0.8).round(),
      );
      quality -= 10;
      if (quality < 15) {
        final fallback = img.encodeJpg(current, quality: 15);
        return Uint8List.fromList(fallback);
      }
    }
  }

  Future<void> _pickMedia() async {
    if (_contentType == 'blog') {
      final media = await ImagePicker().pickMultiImage(
        limit: _blogImageMaxCount,
      );
      if (media.isEmpty) return;
      if (media.length > _blogImageMaxCount) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Select between 1 and 5 images only')),
          );
        }
        return;
      }
      final previewBytes = <Uint8List>[];
      for (final item in media) {
        final bytes = await _compressImageToBytes(item);
        if (bytes != null) previewBytes.add(bytes);
      }
      setState(() {
        _selectedImages
          ..clear()
          ..addAll(media);
        _imagePreviewBytes = previewBytes;
      });
      return;
    }

    final media = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (media == null) return;
    await _setSelectedVideo(media);
  }

  Future<void> _pickThumbnail() async {
    final image = await _pickImageWithCameraChoice(
      context,
      purpose: 'take a video thumbnail',
    );
    if (image == null) return;
    final bytes = await _compressImageToBytes(image);
    if (bytes == null) return;
    setState(() {
      _selectedThumbnail = image;
      _thumbnailPreviewBytes = bytes;
    });
  }

  Future<void> _setSelectedVideo(XFile video) async {
    _selectedVideo = video;
    _selectedThumbnail = null;
    _thumbnailPreviewBytes = null;

    final previousController = _videoPreviewController;
    previousController?.dispose();
    if (kIsWeb) {
      _videoPreviewController = VideoPlayerController.networkUrl(
        Uri.parse(video.path),
      );
    } else {
      _videoPreviewController = VideoPlayerController.file(File(video.path));
    }

    try {
      await _videoPreviewController!.initialize();
      final duration =
          _videoPreviewController!.value.duration.inMilliseconds / 1000.0;
      _videoDurationSeconds = duration;
      _trimStart = 0;
      _trimEnd = duration > 60 ? 60 : duration;
    } catch (_) {
      _videoDurationSeconds = null;
      _trimStart = 0;
      _trimEnd = 60;
    }

    if (mounted) setState(() {});
  }

  bool _isTitleLengthValid() {
    final text = _titleController.text.trim();
    if (text.isEmpty) return true;
    final limit = _contentType == 'blog' ? _blogTitleLimit : _videoTitleLimit;
    return text.length <= limit;
  }

  bool _isDescriptionLengthValid() {
    final text = _descriptionController.text.trim();
    if (text.isEmpty) return true;
    final limit = _contentType == 'blog'
        ? _blogDescriptionLimit
        : _videoDescriptionLimit;
    return text.length <= limit;
  }

  bool _isFlickClipValid() {
    if (_contentType != 'flick' || _selectedVideo == null) return true;
    final duration = _videoDurationSeconds ?? 0;
    if (duration <= 0) return false;
    final selectedLength = (_trimEnd - _trimStart).clamp(0.0, duration);
    return selectedLength <= 60;
  }

  List<String> _buildSearchKeywords(Iterable<Object?> values) {
    final keywords = <String>{};
    for (final value in values) {
      final tokens = '$value'
          .toLowerCase()
          .split(RegExp(r'[^a-z0-9_]+'))
          .where((token) => token.length >= 2);
      for (final token in tokens) {
        final maxLength = token.length.clamp(2, 32);
        for (var length = 2; length <= maxLength; length++) {
          final prefix = token.substring(0, length);
          keywords.add(prefix);
          if (length == maxLength) {
            for (var index = 0; index < prefix.length; index++) {
              keywords.add(
                '${prefix.substring(0, index)}${prefix.substring(index + 1)}',
              );
            }
          }
          if (keywords.length >= 512) {
            return keywords.take(512).toList();
          }
        }
      }
    }
    return keywords.toList();
  }

  Future<void> _linkFlickToDrama({
    required DocumentReference<Map<String, dynamic>> blogRef,
    required Map<String, dynamic> blogData,
    required User user,
  }) async {
    final firestore = FirebaseFirestore.instance;
    final isNewSeries = _linkedDramaSeriesId == 'create-new';
    final playlistRef = isNewSeries
        ? firestore.collection('playlists').doc()
        : firestore.collection('playlists').doc(_linkedDramaSeriesId);
    String coverUrl = '';
    if (isNewSeries) {
      final cover = _dramaCoverImage;
      final coverBytes = _dramaCoverBytes;
      if (cover == null || coverBytes == null) {
        throw StateError('Choose a 9:16 series cover.');
      }
      final safeName = cover.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final coverRef = FirebaseStorage.instance.ref(
        'user_images/${user.uid}/drama_cover_${DateTime.now().millisecondsSinceEpoch}_$safeName',
      );
      await coverRef.putData(
        coverBytes,
        SettableMetadata(contentType: 'image/jpeg'),
      );
      coverUrl = await coverRef.getDownloadURL();
    }

    final episodeRef = playlistRef.collection('episodes').doc();
    await firestore.runTransaction((transaction) async {
      Map<String, dynamic> playlist;
      var existingCount = 0;
      if (isNewSeries) {
        final name = _dramaPlaylistTitleController.text.trim();
        if (name.isEmpty) throw StateError('Drama / Series Name is required.');
        playlist = {
          'authorUid': user.uid,
          'authorName': blogData['author'],
          'authorPhoto': blogData['authorPhoto'] ?? '',
          'name': name,
          'description': _dramaPlaylistDescriptionController.text.trim(),
          'coverImage': coverUrl,
          'contentCategory': blogData['category'],
          'visibility': 'public',
          'createdAt': blogData['date'],
          'items': <String>[],
          'flicksDramaViews': 0,
          'flicksDramaAdViews': 0,
          'flicksDramaAdRevenue': 0,
        };
      } else {
        final playlistSnapshot = await transaction.get(playlistRef);
        if (!playlistSnapshot.exists) {
          throw StateError('This series no longer exists. Reload and retry.');
        }
        playlist = playlistSnapshot.data()!;
        final isDramaSeries =
            playlist['type'] == 'flicks-drama' ||
            playlist['type'] == 'flicks-drama-building' ||
            playlist['category'] == 'Flicks Drama' ||
            playlist['category'] == 'Flicks Drama Building';
        if (playlist['authorUid'] != user.uid ||
            playlist['visibility'] != 'public' ||
            !isDramaSeries ||
            (playlist['status'] != null &&
                playlist['status'] != 'published' &&
                playlist['status'] != 'building')) {
          throw StateError(
            'You can only add episodes to your own active series.',
          );
        }
        existingCount = (playlist['episodeCount'] as num?)?.toInt() ?? 0;
      }

      final episodeNumber = existingCount + 1;
      final qualified = playlist['status'] == 'published' || episodeNumber >= 5;
      final seriesName = '${playlist['name'] ?? 'Flicks Drama'}';
      final searchKeywords = _buildSearchKeywords([
        seriesName,
        playlist['description'],
        blogData['title'],
        blogData['category'],
      ]);
      final episodeData = <String, dynamic>{
        'id': episodeRef.id,
        'playlistId': playlistRef.id,
        'dramaId': playlistRef.id,
        'blogId': blogRef.id,
        'flickId': blogRef.id,
        'episodeNumber': episodeNumber,
        'title': blogData['title'],
        'titleLower': blogData['titleLower'],
        'searchKeywords': _buildSearchKeywords([
          blogData['title'],
          blogData['category'],
        ]),
        'category': 'Flicks Drama',
        'contentCategory': blogData['category'],
        'type': 'flicks-drama',
        'isDramaEpisode': true,
        'video': blogData['video'],
        'duration': blogData['duration'],
        'startTime': blogData['flickStartTime'],
        'endTime': blogData['flickEndTime'],
        'authorUid': user.uid,
        'authorName': blogData['author'],
        'createdAt': blogData['date'],
      };
      final linkedBlog = <String, dynamic>{
        ...blogData,
        'dramaId': playlistRef.id,
        'dramaPlaylistId': playlistRef.id,
        'dramaEpisodeId': episodeRef.id,
        'dramaName': seriesName,
        'episodeNumber': episodeNumber,
        'isDramaEpisode': true,
        'searchKeywords': searchKeywords,
      };

      if (isNewSeries) {
        transaction.set(playlistRef, {
          ...playlist,
          'type': qualified ? 'flicks-drama' : 'flicks-drama-building',
          'category': qualified ? 'Flicks Drama' : 'Flicks Drama Building',
          'status': qualified ? 'published' : 'building',
          'episodeCount': episodeNumber,
          'firstEpisodeId': episodeRef.id,
          'firstEpisodeTitle': blogData['title'],
          'lastEpisodeAddedAt': blogData['date'],
          'searchKeywords': searchKeywords,
          if (qualified) 'qualifiedAt': blogData['date'],
        });
      } else {
        transaction.update(playlistRef, {
          'episodeCount': episodeNumber,
          'firstEpisodeId': existingCount == 0
              ? episodeRef.id
              : playlist['firstEpisodeId'] ?? episodeRef.id,
          'firstEpisodeTitle': existingCount == 0
              ? blogData['title']
              : playlist['firstEpisodeTitle'] ?? blogData['title'],
          'lastEpisodeAddedAt': blogData['date'],
          'searchKeywords': searchKeywords,
          'type': qualified ? 'flicks-drama' : 'flicks-drama-building',
          'category': qualified ? 'Flicks Drama' : 'Flicks Drama Building',
          'status': qualified ? 'published' : 'building',
          if (qualified && playlist['status'] != 'published')
            'qualifiedAt': blogData['date'],
        });
      }
      transaction.set(episodeRef, episodeData);
      transaction.set(blogRef, linkedBlog);
    });
  }

  Future<void> _pickDramaCover() async {
    final image = await _pickImageWithCameraChoice(
      context,
      purpose: 'choose a Flicks Drama cover',
    );
    if (image == null) return;
    final decoded = img.decodeImage(await image.readAsBytes());
    if (decoded == null ||
        !isFlicksDramaVerticalRatio(
          decoded.width.toDouble(),
          decoded.height.toDouble(),
        )) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Cover image must use a 9:16 ratio')),
        );
      }
      return;
    }
    final compressed = await _compressImageToBytes(image);
    if (compressed == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not process this cover image')),
        );
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _dramaCoverImage = image;
      _dramaCoverBytes = compressed;
    });
  }

  Future<void> _pickDramaEpisodeVideo(_DramaEpisodeDraft episode) async {
    final video = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (video == null) return;

    final oldController = episode.metadataController;
    episode.metadataController = null;
    oldController?.dispose();
    episode.video = video;
    episode.durationSeconds = null;
    episode.videoSize = null;
    if (mounted) setState(() {});

    final controller = kIsWeb
        ? VideoPlayerController.networkUrl(Uri.parse(video.path))
        : VideoPlayerController.file(File(video.path));
    episode.metadataController = controller;
    try {
      await controller.initialize();
      if (!mounted || !identical(episode.metadataController, controller)) {
        return;
      }
      final duration = controller.value.duration.inMilliseconds / 1000;
      final size = controller.value.size;
      setState(() {
        episode.durationSeconds = duration;
        episode.videoSize = size;
      });
      if (!isValidFlicksDramaDuration(duration)) {
        _showDramaMessage(
          'Each episode must be between 10 seconds and 3 minutes',
        );
      } else if (!isFlicksDramaVerticalRatio(size.width, size.height)) {
        _showDramaMessage('Each episode video must use a 9:16 ratio');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        episode.durationSeconds = null;
        episode.videoSize = null;
      });
      _showDramaMessage('Could not read the selected video: $error');
    }
  }

  void _showDramaMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _addDramaEpisode() {
    setState(() => _dramaEpisodes.add(_DramaEpisodeDraft()));
  }

  void _removeDramaEpisode(int index) {
    if (_dramaEpisodes.length <= 5) return;
    final removed = _dramaEpisodes.removeAt(index);
    removed.dispose();
    setState(() {});
  }

  Future<void> _publishFlicksDramaPlaylist() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showDramaMessage('Login first to publish');
      return;
    }
    final playlistTitle = _dramaPlaylistTitleController.text.trim();
    if (playlistTitle.isEmpty) {
      _showDramaMessage('Playlist title is required');
      return;
    }
    if (_dramaCoverImage == null || _dramaCoverBytes == null) {
      _showDramaMessage('Add a 9:16 playlist thumbnail');
      return;
    }
    if (_dramaEpisodes.length < 5) {
      _showDramaMessage('A Flicks Drama playlist needs at least 5 videos');
      return;
    }
    for (var index = 0; index < _dramaEpisodes.length; index++) {
      final episode = _dramaEpisodes[index];
      final duration = episode.durationSeconds;
      final size = episode.videoSize;
      if (episode.video == null || duration == null || size == null) {
        _showDramaMessage('Choose and validate video EP.${index + 1}');
        return;
      }
      if (!isValidFlicksDramaDuration(duration)) {
        _showDramaMessage(
          'EP.${index + 1} must be between 10 seconds and 3 minutes',
        );
        return;
      }
      if (!isFlicksDramaVerticalRatio(size.width, size.height)) {
        _showDramaMessage('EP.${index + 1} video must use a 9:16 ratio');
        return;
      }
    }

    setState(() => _uploading = true);
    try {
      final firestore = FirebaseFirestore.instance;
      final storage = FirebaseStorage.instance;
      final authorSnapshot = await firestore
          .collection('users')
          .doc(user.uid)
          .get();
      final authorData = authorSnapshot.data() ?? const <String, dynamic>{};
      final authorName =
          '${authorData['name'] ?? user.displayName ?? 'Viyou creator'}';
      final playlistRef = firestore.collection('playlists').doc();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final coverRef = storage.ref(
        'user_thumbnails/${user.uid}/${timestamp}_${_dramaCoverImage!.name}',
      );
      await coverRef.putData(
        _dramaCoverBytes!,
        SettableMetadata(contentType: 'image/jpeg'),
      );
      final coverUrl = await coverRef.getDownloadURL();
      final episodeRefs = List.generate(
        _dramaEpisodes.length,
        (_) => playlistRef.collection('episodes').doc(),
      );
      final episodeTitles = <String>[];
      final episodeVideos = <String>[];

      for (var index = 0; index < _dramaEpisodes.length; index++) {
        final draft = _dramaEpisodes[index];
        final title = flicksDramaEpisodeTitle(
          draft.titleController.text,
          index + 1,
        );
        final file = draft.video!;
        final videoRef = storage.ref(
          'user_videos/${user.uid}/${timestamp}_ep${index + 1}_${file.name}',
        );
        final metadata = SettableMetadata(
          contentType: videoContentTypeForName(
            file.name,
            mimeType: file.mimeType,
          ),
        );
        if (kIsWeb) {
          await videoRef.putData(await file.readAsBytes(), metadata);
        } else {
          await videoRef.putFile(File(file.path), metadata);
        }
        episodeTitles.add(title);
        episodeVideos.add(await videoRef.getDownloadURL());
      }

      final now = Timestamp.now();
      for (var start = 0; start < _dramaEpisodes.length; start += 450) {
        final batch = firestore.batch();
        final end = (start + 450).clamp(0, _dramaEpisodes.length);
        for (var index = start; index < end; index++) {
          final draft = _dramaEpisodes[index];
          batch.set(episodeRefs[index], {
            'playlistId': playlistRef.id,
            'episodeNumber': index + 1,
            'title': episodeTitles[index],
            'titleLower': episodeTitles[index].toLowerCase(),
            'category': 'Flicks Drama',
            'type': 'flicks-drama',
            'isDramaEpisode': true,
            'video': episodeVideos[index],
            'duration': draft.durationSeconds,
            'authorUid': user.uid,
            'authorName': authorName,
            'createdAt': now,
          });
        }
        if (start + 450 >= _dramaEpisodes.length) {
          batch.set(playlistRef, {
            'authorUid': user.uid,
            'authorName': authorName,
            'name': playlistTitle,
            'description': _dramaPlaylistDescriptionController.text.trim(),
            'firstEpisodeTitle': episodeTitles.first,
            'category': 'Flicks Drama',
            'visibility': 'public',
            'status': 'published',
            'createdAt': now,
            'coverImage': coverUrl,
            'type': 'flicks-drama',
            'episodeCount': _dramaEpisodes.length,
            'firstEpisodeId': episodeRefs.first.id,
          });
        }
        await batch.commit();
      }

      if (!mounted) return;
      widget.onPublished?.call();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Flicks Drama playlist published')),
      );
      Navigator.pop(context);
    } on FirebaseException catch (error) {
      debugPrint('Flicks Drama upload failed: ${error.message}');
      _showDramaMessage('Could not publish playlist: ${error.message}');
    } catch (error) {
      debugPrint('Flicks Drama upload failed: $error');
      _showDramaMessage('Could not publish playlist: $error');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _publish() async {
    if (_contentType == 'flick-drama') {
      await _publishFlicksDramaPlaylist();
      return;
    }
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Login first to publish')));
      }
      return;
    }

    final titleText = _titleController.text.trim();
    final descriptionText = _descriptionController.text.trim();

    if (_contentType == 'blog' && titleText.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Blog title is required')));
      return;
    }

    if (_contentType == 'blog' && descriptionText.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Blog content must be at least 1 character'),
        ),
      );
      return;
    }

    if (!_isTitleLengthValid()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _contentType == 'blog'
                ? 'Blog title must be 100 characters or less'
                : 'Video title must be 100 characters or less',
          ),
        ),
      );
      return;
    }

    if (!_isDescriptionLengthValid()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _contentType == 'blog'
                ? 'Blog description must be 10000 characters or less'
                : 'Video description must be 1000 characters or less',
          ),
        ),
      );
      return;
    }

    if (_contentType != 'blog' && _selectedVideo == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Choose a video first')));
      return;
    }

    if (!_isFlickClipValid()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Flick clip must be 60 seconds or less')),
      );
      return;
    }

    if (_contentType == 'flick' &&
        _linkedDramaSeriesId == 'create-new' &&
        (_dramaPlaylistTitleController.text.trim().isEmpty ||
            _dramaCoverImage == null ||
            _dramaCoverBytes == null)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Add a series name and 9:16 cover image first'),
        ),
      );
      return;
    }

    if (_contentType != 'blog' && _selectedVideo != null) {
      final maxSizeMb = await _maxVideoUploadSizeMb();
      final selectedSize = await _selectedVideo!.length();
      if (!mounted) return;
      if (selectedSize > maxSizeMb * 1024 * 1024) {
        final typeLabel = _contentType == 'flick' ? 'Flick' : 'Long video';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$typeLabel limit is ${maxSizeMb}MB')),
        );
        return;
      }
    }

    setState(() => _uploading = true);

    try {
      String? videoUrl;
      String? thumbnailUrl;
      final imageUrls = <String>[];
      final timestamp = DateTime.now().millisecondsSinceEpoch;

      if (_contentType == 'blog') {
        for (final image in _selectedImages) {
          final compressed = await _compressImageToBytes(image);
          if (compressed == null) continue;
          final fileName = '${timestamp}_${image.name}';
          final storageRef = FirebaseStorage.instance.ref(
            'user_images/${currentUser.uid}/$fileName',
          );
          await storageRef.putData(
            compressed,
            SettableMetadata(contentType: 'image/jpeg'),
          );
          imageUrls.add(await storageRef.getDownloadURL());
        }
      }

      if (_selectedVideo != null) {
        final fileName = '${timestamp}_${_selectedVideo!.name}';
        final storageRef = FirebaseStorage.instance.ref(
          'user_videos/${currentUser.uid}/$fileName',
        );
        await storageRef.putData(
          await _selectedVideo!.readAsBytes(),
          SettableMetadata(
            contentType: videoContentTypeForName(
              _selectedVideo!.name,
              mimeType: _selectedVideo!.mimeType,
            ),
          ),
        );
        videoUrl = await storageRef.getDownloadURL();
      }

      if (_selectedThumbnail != null) {
        final compressed = await _compressImageToBytes(_selectedThumbnail!);
        if (compressed != null) {
          final fileName = '${timestamp}_${_selectedThumbnail!.name}';
          final storageRef = FirebaseStorage.instance.ref(
            'user_thumbnails/${currentUser.uid}/$fileName',
          );
          await storageRef.putData(
            compressed,
            SettableMetadata(contentType: 'image/jpeg'),
          );
          thumbnailUrl = await storageRef.getDownloadURL();
        }
      }

      final authorSnapshot = await FirebaseFirestore.instance
          .collection('users')
          .doc(currentUser.uid)
          .get();
      final authorData = authorSnapshot.data() ?? const <String, dynamic>{};
      final followers = authorData['followers'];
      final overrideFollowers = authorData['followerCountOverride'];
      final followerCount = overrideFollowers is num
          ? overrideFollowers.toInt()
          : followers is List
          ? followers.length
          : followers is num
          ? followers.toInt()
          : 0;
      final authorVerified =
          authorData['isVerified'] == true || followerCount >= 200;

      final finalTitle = titleText.isEmpty
          ? (_contentType == 'blog'
                ? 'Untitled blog'
                : (_contentType == 'flick'
                      ? 'Untitled flick'
                      : 'Untitled video'))
          : titleText;

      final payload = <String, dynamic>{
        'title': finalTitle,
        'titleLower': finalTitle.toLowerCase(),
        'searchKeywords': _buildSearchKeywords([
          finalTitle,
          _category,
          descriptionText,
        ]),
        'category': _category,
        'author':
            authorData['name'] ??
            currentUser.displayName ??
            currentUser.email?.split('@').first ??
            'Viyou creator',
        'authorUid': currentUser.uid,
        'authorPhoto': authorData['photoURL'] ?? currentUser.photoURL,
        'authorVerified': authorVerified,
        'content': descriptionText,
        'isFlicker': _contentType == 'flick',
        'video': videoUrl,
        'thumbnail': thumbnailUrl,
        'image': imageUrls.isNotEmpty ? imageUrls.first : null,
        'images': imageUrls,
        'date': DateTime.now().toIso8601String(),
        'comments': [],
        'likes': [],
        'views': 0,
        'status': 'published',
        'visibility': 'public',
        'duration': _videoDurationSeconds ?? 0,
        'flickStartTime': _contentType == 'flick' ? _trimStart : null,
        'flickEndTime': _contentType == 'flick' ? _trimEnd : null,
      };

      final blogRef = FirebaseFirestore.instance.collection('blogs').doc();
      if (_contentType == 'flick' && _linkedDramaSeriesId.isNotEmpty) {
        await _linkFlickToDrama(
          blogRef: blogRef,
          blogData: payload,
          user: currentUser,
        );
      } else {
        await blogRef.set(payload);
      }

      widget.onPublished?.call();

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Published successfully')));
        Navigator.pop(context);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Publish failed: $error')));
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Widget _buildFlickDramaLinkFields() =>
      FutureBuilder<List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
        future: _ownedDramaSeriesFuture,
        builder: (context, snapshot) {
          final series = snapshot.data ?? const [];
          final selectedSeries = series
              .where((item) => item.id == _linkedDramaSeriesId)
              .toList();
          final selectedEpisodeCount = selectedSeries.isEmpty
              ? 0
              : (selectedSeries.first.data()['episodeCount'] as num?)
                        ?.toInt() ??
                    0;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<String>(
                isExpanded: true,
                value: _linkedDramaSeriesId,
                decoration: const InputDecoration(
                  labelText: 'Link to Series / Flick-Drama',
                ),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Standalone Flick'),
                  ),
                  const DropdownMenuItem(
                    value: 'create-new',
                    child: Text('Create New Drama'),
                  ),
                  ...series.map((document) {
                    final data = document.data();
                    final count = (data['episodeCount'] as num?)?.toInt() ?? 0;
                    final state = data['status'] == 'published'
                        ? 'Published'
                        : 'Building';
                    return DropdownMenuItem(
                      value: document.id,
                      child: Text(
                        '${data['name'] ?? 'Untitled series'} · $count episodes · $state',
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  }),
                ],
                onChanged: _uploading
                    ? null
                    : (value) =>
                          setState(() => _linkedDramaSeriesId = value ?? ''),
              ),
              if (_linkedDramaSeriesId.isNotEmpty &&
                  _linkedDramaSeriesId != 'create-new')
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'The next upload will be Part ${selectedEpisodeCount + 1}.',
                    style: TextStyle(color: Colors.grey[400], fontSize: 12),
                  ),
                ),
              if (_linkedDramaSeriesId == 'create-new') ...[
                const SizedBox(height: 10),
                TextField(
                  controller: _dramaPlaylistTitleController,
                  maxLength: 100,
                  decoration: const InputDecoration(
                    labelText: 'Drama / Series Name *',
                  ),
                ),
                TextField(
                  controller: _dramaPlaylistDescriptionController,
                  maxLength: 10000,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'Series Description (optional)',
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _uploading ? null : _pickDramaCover,
                  icon: const Icon(Icons.image_outlined),
                  label: Text(
                    _dramaCoverImage?.name ?? 'Choose 9:16 series cover *',
                  ),
                ),
                Text(
                  _dramaCoverImage == null
                      ? 'Series will remain Building until it reaches 5 parts.'
                      : 'Cover selected. Series will remain Building until it reaches 5 parts.',
                  style: TextStyle(color: Colors.grey[400], fontSize: 12),
                ),
              ],
              if (snapshot.hasError)
                Text(
                  'Could not load your series: ${snapshot.error}',
                  style: const TextStyle(color: Colors.redAccent),
                ),
            ],
          );
        },
      );

  Widget _buildDramaPlaylistForm() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        controller: _dramaPlaylistTitleController,
        maxLength: 100,
        decoration: const InputDecoration(
          labelText: 'Playlist title *',
          hintText: 'Name this Flicks Drama playlist',
          filled: true,
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _dramaPlaylistDescriptionController,
        maxLength: 1000,
        maxLines: 3,
        decoration: const InputDecoration(
          labelText: 'Playlist description (optional)',
          filled: true,
        ),
      ),
      const SizedBox(height: 12),
      OutlinedButton.icon(
        onPressed: _uploading ? null : _pickDramaCover,
        icon: const Icon(Icons.image_outlined),
        label: Text(
          _dramaCoverImage == null
              ? 'Add 9:16 playlist thumbnail *'
              : 'Change playlist thumbnail',
        ),
      ),
      if (_dramaCoverBytes != null) ...[
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerLeft,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: AspectRatio(
              aspectRatio: 9 / 16,
              child: Image.memory(_dramaCoverBytes!, fit: BoxFit.cover),
            ),
          ),
        ),
      ],
      const SizedBox(height: 20),
      Row(
        children: [
          const Expanded(
            child: Text(
              'Episodes',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ),
          Text(
            '${_dramaEpisodes.length} videos',
            style: const TextStyle(color: Colors.white60),
          ),
        ],
      ),
      const SizedBox(height: 4),
      const Text(
        'At least 5 videos are required. Each episode must be vertical (9:16) and 10 seconds to 3 minutes long.',
        style: TextStyle(color: Colors.white60, fontSize: 12),
      ),
      const SizedBox(height: 12),
      ...List<Widget>.generate(_dramaEpisodes.length, (index) {
        final episode = _dramaEpisodes[index];
        final duration = episode.durationSeconds;
        final videoSize = episode.videoSize;
        final durationValid =
            duration != null && isValidFlicksDramaDuration(duration);
        final ratioValid =
            videoSize != null &&
            isFlicksDramaVerticalRatio(videoSize.width, videoSize.height);
        final metadataReady = duration != null && videoSize != null;
        final validationColor = !metadataReady
            ? Colors.white60
            : durationValid && ratioValid
            ? const Color(0xff34d399)
            : const Color(0xfff87171);
        return Card(
          color: const Color(0xff151515),
          margin: const EdgeInsets.only(bottom: 10),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'EP.${index + 1}',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                    ),
                    if (_dramaEpisodes.length > 5)
                      IconButton(
                        tooltip: 'Remove episode',
                        onPressed: _uploading
                            ? null
                            : () => _removeDramaEpisode(index),
                        icon: const Icon(
                          Icons.delete_outline_rounded,
                          color: Colors.white60,
                        ),
                      ),
                  ],
                ),
                TextField(
                  controller: episode.titleController,
                  maxLength: 100,
                  decoration: InputDecoration(
                    labelText: 'Episode title (optional)',
                    hintText: 'Defaults to F-D EP.${index + 1}',
                    counterText: '',
                    filled: true,
                    fillColor: const Color(0xff101010),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _uploading
                      ? null
                      : () => _pickDramaEpisodeVideo(episode),
                  icon: const Icon(Icons.video_library_outlined),
                  label: Text(
                    episode.video?.name ?? 'Choose episode video *',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (episode.video != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    !metadataReady
                        ? 'Checking video format...'
                        : '${duration.toStringAsFixed(1)} seconds • ${ratioValid ? '9:16' : 'Not 9:16'} • ${durationValid ? 'Valid length' : 'Must be 10–180 seconds'}',
                    style: TextStyle(color: validationColor, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
        );
      }),
      OutlinedButton.icon(
        onPressed: _uploading ? null : _addDramaEpisode,
        icon: const Icon(Icons.add_circle_outline_rounded),
        label: const Text('Add video to playlist'),
      ),
      const SizedBox(height: 16),
    ],
  );

  Widget _typeTab(String value, IconData icon, String label) {
    final selected = _contentType == value;
    return SizedBox(
      width: value == 'flick-drama' ? 190 : 158,
      child: InkWell(
        onTap: () => setState(() => _contentType = value),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border(
              bottom: BorderSide(
                color: selected ? const Color(0xff6366f1) : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 18,
                  color: selected ? Colors.white : const Color(0xff8b8b8b),
                ),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? Colors.white : const Color(0xff8b8b8b),
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewSection() {
    if (_contentType == 'blog') {
      if (_imagePreviewBytes.isEmpty) return const SizedBox.shrink();
      return Container(
        margin: const EdgeInsets.only(bottom: 14),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final bytes in _imagePreviewBytes)
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.memory(
                  bytes,
                  width: 120,
                  height: 120,
                  fit: BoxFit.cover,
                ),
              ),
          ],
        ),
      );
    }

    final showVideoPreview =
        _selectedVideo != null && _videoPreviewController != null;
    final selectedDuration = _videoDurationSeconds == null
        ? 0.0
        : (_trimEnd - _trimStart).clamp(0.0, _videoDurationSeconds!);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showVideoPreview)
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: AspectRatio(
                aspectRatio: _contentType == 'flick' ? 9 / 16 : 16 / 9,
                child: VideoPlayer(_videoPreviewController!),
              ),
            ),
          ),
        if (_selectedThumbnailBytes != null)
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: AspectRatio(
                  aspectRatio: _contentType == 'flick' ? 9 / 16 : 16 / 9,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.memory(
                      _selectedThumbnailBytes!,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (_contentType == 'flick' &&
            _selectedVideo != null &&
            _videoDurationSeconds != null)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xff171717),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Trim flick segment',
                  style: TextStyle(
                    color: Color(0xfff59e0b),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'Selected length: ${selectedDuration.toStringAsFixed(1)}s / 60s',
                  style: const TextStyle(color: Colors.white70),
                ),
                const SizedBox(height: 8),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    activeTrackColor: const Color(0xff6366f1),
                    inactiveTrackColor: Colors.white24,
                    thumbColor: Colors.white,
                    overlayColor: const Color(
                      0xff6366f1,
                    ).withValues(alpha: 0.2),
                  ),
                  child: Column(
                    children: [
                      Slider(
                        value: _trimStart,
                        min: 0,
                        max: (_videoDurationSeconds ?? 0) > 0
                            ? (_videoDurationSeconds! - 0.5).clamp(0.0, 9999.0)
                            : 0,
                        divisions:
                            ((_videoDurationSeconds ?? 0) > 0
                                    ? (_videoDurationSeconds! * 10).round()
                                    : 1)
                                .clamp(1, 600),
                        onChanged: (value) {
                          if (value >= _trimEnd) {
                            setState(() => _trimStart = _trimEnd - 0.5);
                          } else {
                            setState(() => _trimStart = value);
                          }
                        },
                        label: '${_trimStart.toStringAsFixed(1)}s',
                      ),
                      Slider(
                        value: _trimEnd,
                        min: _trimStart + 0.5,
                        max: _videoDurationSeconds ?? 60,
                        divisions:
                            ((_videoDurationSeconds ?? 0) > 0
                                    ? (_videoDurationSeconds! * 10).round()
                                    : 60)
                                .clamp(1, 600),
                        onChanged: (value) {
                          final maxAllowed = (_videoDurationSeconds ?? 60)
                              .clamp(0.0, 60.0);
                          if ((value - _trimStart) > 60) {
                            setState(() => _trimEnd = _trimStart + 60);
                          } else {
                            setState(
                              () => _trimEnd = value.clamp(
                                _trimStart + 0.5,
                                maxAllowed,
                              ),
                            );
                          }
                        },
                        label: '${_trimEnd.toStringAsFixed(1)}s',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final titleLimit = _contentType == 'blog'
        ? _blogTitleLimit
        : _videoTitleLimit;
    final descriptionLimit = _contentType == 'blog'
        ? _blogDescriptionLimit
        : _videoDescriptionLimit;
    final mediaLabel = _contentType == 'blog'
        ? (_selectedImages.isEmpty
              ? 'Add blog images (optional)'
              : '${_selectedImages.length} image${_selectedImages.length == 1 ? '' : 's'} selected')
        : (_selectedVideo == null ? 'Choose video' : _selectedVideo!.name);
    final thumbnailLabel = _selectedThumbnail == null
        ? 'Choose thumbnail (optional)'
        : _selectedThumbnail!.name;

    return Scaffold(
      backgroundColor: const Color(0xff0a0a0a),
      appBar: AppBar(
        backgroundColor: const Color(0xff0a0a0a),
        elevation: 0,
        leading: IconButton(
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.arrow_back_rounded),
        ),
        title: const Text('Create'),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 8),
                  const Center(
                    child: Text(
                      'Share Your Story ✨',
                      style: TextStyle(
                        color: Color(0xfff59e0b),
                        fontSize: 30,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text(
                      _contentType == 'flick-drama'
                          ? 'Create a Flicks Drama playlist with 5 or more vertical episodes.'
                          : 'Publish blogs and Flicks, grow your audience, and build your community.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Color(0xffcfcfcf),
                        fontSize: 14,
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: const Color(0xff121212),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.08),
                      ),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _typeTab(
                            'blog',
                            Icons.edit_note_rounded,
                            'Blog Post',
                          ),
                          _typeTab(
                            'video',
                            Icons.play_circle_outline_rounded,
                            'Long Video',
                          ),
                          _typeTab('flick', Icons.bolt_rounded, 'Flick'),
                          _typeTab(
                            'flick-drama',
                            Icons.video_library_rounded,
                            'Flicks Drama',
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (_contentType == 'flick-drama') _buildDramaPlaylistForm(),
                  if (_contentType != 'flick-drama') ...[
                    TextField(
                      controller: _titleController,
                      maxLength: titleLimit,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: _contentType == 'blog'
                            ? 'Ex: भारत की शानदार जीत...'
                            : 'Ex: My Long Video Title...',
                        labelText: _contentType == 'blog'
                            ? 'Title'
                            : 'Title (Optional)',
                        counterText: '',
                        filled: true,
                        fillColor: const Color(0xff171717),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(
                            color: Color(0xff6366f1),
                            width: 1.2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        '${_titleController.text.length} / $titleLimit',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      value: _category,
                      items:
                          [
                                'Entertainment',
                                'Music',
                                'Vlogs',
                                'Gaming',
                                'Education',
                                'Sports',
                                'News & Politics',
                                'Science & Technology',
                                'Comedy',
                                'Travel & Events',
                                'Fashion & Beauty',
                                'Food',
                                'Devotional',
                                'Gym & Fitness',
                                'Health',
                                'Podcasts',
                                'Others',
                              ]
                              .map(
                                (value) => DropdownMenuItem(
                                  value: value,
                                  child: Text(value),
                                ),
                              )
                              .toList(),
                      onChanged: (value) =>
                          setState(() => _category = value ?? _category),
                      decoration: InputDecoration(
                        labelText: 'Category',
                        filled: true,
                        fillColor: const Color(0xff171717),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(
                            color: Color(0xff6366f1),
                            width: 1.2,
                          ),
                        ),
                      ),
                    ),
                    if (_contentType == 'flick') ...[
                      const SizedBox(height: 14),
                      _buildFlickDramaLinkFields(),
                    ],
                    const SizedBox(height: 14),
                    TextField(
                      controller: _descriptionController,
                      maxLength: descriptionLimit,
                      onChanged: (_) => setState(() {}),
                      maxLines: 5,
                      decoration: InputDecoration(
                        labelText: _contentType == 'blog'
                            ? 'Description'
                            : 'Description (Optional)',
                        hintText: _contentType == 'blog'
                            ? 'Write a clear description for your audience...'
                            : 'Description for your video... (Optional)',
                        counterText: '',
                        filled: true,
                        fillColor: const Color(0xff171717),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(
                            color: Color(0xff6366f1),
                            width: 1.2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        '${_descriptionController.text.length} / $descriptionLimit',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    _buildPreviewSection(),
                    if (_contentType == 'blog')
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xff161616),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.07),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.image_outlined,
                              color: Color(0xfff59e0b),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                mediaLabel,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white),
                              ),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: _uploading ? null : _pickMedia,
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(
                                  color: Color(0xff6366f1),
                                ),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              child: const Text('Browse'),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xff161616),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.07),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.video_library_outlined,
                              color: Color(0xfff59e0b),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                mediaLabel,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white),
                              ),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: _uploading ? null : _pickMedia,
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(
                                  color: Color(0xff6366f1),
                                ),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              child: const Text('Select'),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xff161616),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.07),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.image_outlined,
                              color: Color(0xfff59e0b),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                thumbnailLabel,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white),
                              ),
                            ),
                            const SizedBox(width: 10),
                            OutlinedButton(
                              onPressed: _uploading ? null : _pickThumbnail,
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(
                                  color: Color(0xff6366f1),
                                ),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              child: const Text('Thumbnail'),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: TextButton(
                            onPressed: _uploading
                                ? null
                                : () => Navigator.pop(context),
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xffd1d5db),
                              padding: const EdgeInsets.symmetric(vertical: 14),
                            ),
                            child: const Text('Cancel'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            onPressed: _uploading ? null : _publish,
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xff6366f1),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            child: _uploading
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Text('Publish'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    for (final controller in _tabTitleControllers.values) {
      controller.dispose();
    }
    _dramaPlaylistTitleController.dispose();
    _dramaPlaylistDescriptionController.dispose();
    for (final episode in _dramaEpisodes) {
      episode.dispose();
    }
    for (final controller in _tabDescriptionControllers.values) {
      controller.dispose();
    }
    for (final controller in _tabVideoControllers.values) {
      controller?.dispose();
    }
    super.dispose();
  }
}

class UserProfile {
  const UserProfile({
    this.userId = '',
    required this.name,
    required this.username,
    required this.photoUrl,
    required this.followers,
    required this.following,
    required this.postsList,
    this.bio = '',
    this.email = '',
    this.isVerified = false,
  });

  static const empty = UserProfile(
    name: '',
    username: '',
    photoUrl: null,
    followers: 0,
    following: 0,
    postsList: [],
  );

  final String name;
  final String userId;
  final String username;
  final String? photoUrl;
  final int followers;
  final int following;
  final List<BlogRecord> postsList;
  final String bio;
  final String email;
  final bool isVerified;

  int get posts => postsList.length;

  factory UserProfile.fromDocument(
    DocumentSnapshot<Map<String, dynamic>> document,
    User? user,
    List<BlogRecord> posts,
  ) {
    final data = document.data() ?? {};
    final followers = data['followers'];
    final following = data['following'];
    final followerCountOverride = data['followerCountOverride'];
    final followerCount = followerCountOverride is num
        ? followerCountOverride.toInt()
        : followers is List
        ? followers.length
        : (followers is num ? followers.toInt() : 0);
    return UserProfile(
      userId: document.id,
      name:
          '${data['name'] ?? user?.displayName ?? user?.email?.split('@').first ?? ''}',
      username: '${data['username'] ?? ''}',
      photoUrl: data['photoURL'] as String? ?? user?.photoURL,
      followers: followers is List
          ? followers.length
          : (followers is int ? followers : 0),
      isVerified: data['isVerified'] == true || followerCount >= 200,
      following: following is List
          ? following.length
          : (following is int ? following : 0),
      postsList: posts,
      bio: '${data['bio'] ?? ''}',
      email: '${data['email'] ?? user?.email ?? ''}',
    );
  }
}

final Map<String, Future<String?>> _creatorPhotoRequests = {};

Future<String?> _loadCreatorPhoto(String? creatorUid) {
  final uid = creatorUid?.trim() ?? '';
  if (uid.isEmpty) return Future<String?>.value();
  return _creatorPhotoRequests.putIfAbsent(uid, () async {
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .get();
      final photo = snapshot.data()?['photoURL'];
      return photo is String && photo.trim().isNotEmpty ? photo.trim() : null;
    } catch (error) {
      _creatorPhotoRequests.remove(uid);
      debugPrint('Could not load current creator photo for $uid: $error');
      return null;
    }
  });
}

void _updateCreatorPhotoCache(String creatorUid, String photoUrl) {
  _creatorPhotoRequests[creatorUid] = Future<String?>.value(photoUrl);
}

class _CreatorAvatar extends StatelessWidget {
  const _CreatorAvatar({
    required this.creatorUid,
    required this.fallbackPhoto,
    required this.name,
    required this.radius,
  });

  final String? creatorUid;
  final String? fallbackPhoto;
  final String name;
  final double radius;

  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: _loadCreatorPhoto(creatorUid),
    builder: (context, snapshot) {
      final photo = snapshot.data ?? fallbackPhoto;
      final image = _creatorAvatarProvider(photo);
      return CircleAvatar(
        radius: radius,
        backgroundImage: image,
        child: image == null
            ? Text(name.isEmpty ? 'V' : name[0].toUpperCase())
            : null,
      );
    },
  );
}

ImageProvider? _creatorAvatarProvider(String? source) {
  if (source == null || source.isEmpty) return null;
  if (source.startsWith('data:image/')) {
    final comma = source.indexOf(',');
    if (comma < 0) return null;
    try {
      return ResizeImage(
        MemoryImage(base64Decode(source.substring(comma + 1))),
        width: 192,
      );
    } catch (_) {
      return null;
    }
  }
  if (source.startsWith('http://') || source.startsWith('https://')) {
    return ResizeImage(NetworkImage(source), width: 192);
  }
  return null;
}

Future<void> _openCreatorProfilePage(
  BuildContext context,
  String? creatorUid,
) async {
  if (creatorUid == null || creatorUid.isEmpty) return;
  final profileFuture = FirebaseFirestore.instance
      .collection('users')
      .doc(creatorUid)
      .get();
  final postsFuture = FirebaseFirestore.instance
      .collection('blogs')
      .where('authorUid', isEqualTo: creatorUid)
      .where('status', isEqualTo: 'published')
      .limit(30)
      .get();
  final profileSnapshot = await profileFuture;
  if (!profileSnapshot.exists) return;
  final postsSnapshot = await postsFuture;
  if (!context.mounted) return;
  final currentUser = FirebaseAuth.instance.currentUser;
  if (currentUser != null && currentUser.uid != creatorUid) {
    final currentUserSnapshot = await FirebaseFirestore.instance
        .collection('users')
        .doc(currentUser.uid)
        .get();
    final currentUserData = currentUserSnapshot.data() ?? const {};
    final targetUserData = profileSnapshot.data() ?? const {};
    final hasRestrictedTarget = List<String>.from(
      currentUserData['blockedUsers'] ?? const <dynamic>[],
    ).contains(creatorUid);
    final isRestrictedByTarget =
        List<String>.from(
          currentUserData['blockedBy'] ?? const <dynamic>[],
        ).contains(creatorUid) ||
        List<String>.from(
          targetUserData['blockedUsers'] ?? const <dynamic>[],
        ).contains(currentUser.uid);
    if (hasRestrictedTarget || isRestrictedByTarget) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This profile is not available to you.')),
      );
      return;
    }
  }
  final profile = UserProfile.fromDocument(
    profileSnapshot,
    currentUser?.uid == creatorUid ? currentUser : null,
    postsSnapshot.docs.map(BlogRecord.fromDocument).toList(),
  );
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => ViyouPublicProfilePage(profile: profile),
    ),
  );
}

class _CreatorFollowStore extends ChangeNotifier {
  static final instance = _CreatorFollowStore();

  String? _userId;
  final Set<String> _following = <String>{};
  Future<void>? _loading;
  bool _loaded = false;

  bool get isLoaded => _loaded;
  String? get userId => _userId;
  List<String> get followingUserIds => List<String>.unmodifiable(_following);

  bool isFollowing(String creatorUid) => _following.contains(creatorUid);

  Future<void> ensureLoaded() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      if (_userId != null || _following.isNotEmpty) {
        _userId = null;
        _loading = null;
        _loaded = false;
        _following.clear();
        notifyListeners();
      }
      return;
    }
    if (_userId == user.uid && _loaded) return;
    if (_userId == user.uid && _loading != null) return _loading;

    _userId = user.uid;
    _loaded = false;
    _following.clear();
    notifyListeners();
    final load = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get()
        .then((snapshot) {
          if (_userId != user.uid) return;
          final following = snapshot.data()?['following'];
          if (following is List) {
            _following.addAll(following.whereType<String>());
          }
          _loaded = true;
        });
    _loading = load;
    try {
      await load;
    } finally {
      if (_userId == user.uid) {
        _loading = null;
        notifyListeners();
      }
    }
  }

  void syncFromUserDocument(String userId, Object? rawFollowing) {
    if (_userId != userId) {
      _userId = userId;
      _following.clear();
    }
    _following.clear();
    if (rawFollowing is List) {
      _following.addAll(rawFollowing.whereType<String>());
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> toggle(String creatorUid) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) throw StateError('Log in to follow creators');
    if (creatorUid == user.uid) return;
    await ensureLoaded();
    final wasFollowing = _following.contains(creatorUid);
    if (wasFollowing) {
      _following.remove(creatorUid);
    } else {
      _following.add(creatorUid);
    }
    notifyListeners();

    final currentUserRef = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid);
    final creatorRef = FirebaseFirestore.instance
        .collection('users')
        .doc(creatorUid);
    try {
      await Future.wait([
        currentUserRef.set({
          'following': wasFollowing
              ? FieldValue.arrayRemove([creatorUid])
              : FieldValue.arrayUnion([creatorUid]),
        }, SetOptions(merge: true)),
        creatorRef.set({
          'followers': wasFollowing
              ? FieldValue.arrayRemove([user.uid])
              : FieldValue.arrayUnion([user.uid]),
        }, SetOptions(merge: true)),
      ]);
    } catch (_) {
      if (wasFollowing) {
        _following.add(creatorUid);
      } else {
        _following.remove(creatorUid);
      }
      notifyListeners();
      rethrow;
    }
    if (!wasFollowing) {
      try {
        await FirebaseFirestore.instance.collection('notifications').add({
          'recipientUid': creatorUid,
          'senderUid': user.uid,
          'senderName': user.displayName ?? 'Someone',
          'type': 'follow',
          'date': DateTime.now().toIso8601String(),
          'read': false,
        });
      } catch (_) {
        // Follow state is already saved; notification failure is non-fatal.
      }
    }
  }
}

class _CreatorFollowButton extends StatefulWidget {
  const _CreatorFollowButton({required this.creatorUid});

  final String? creatorUid;

  @override
  State<_CreatorFollowButton> createState() => _CreatorFollowButtonState();
}

class _CreatorFollowButtonState extends State<_CreatorFollowButton> {
  @override
  Widget build(BuildContext context) {
    final creatorUid = widget.creatorUid;
    final user = FirebaseAuth.instance.currentUser;
    if (creatorUid == null || creatorUid.isEmpty || creatorUid == user?.uid) {
      return const SizedBox.shrink();
    }

    final store = _CreatorFollowStore.instance;
    if (store.userId != user?.uid || (user != null && !store.isLoaded)) {
      unawaited(store.ensureLoaded());
    }
    return AnimatedBuilder(
      animation: store,
      builder: (context, _) {
        final isFollowing = store.isFollowing(creatorUid);
        return OutlinedButton.icon(
          onPressed: user != null && !store.isLoaded
              ? null
              : () async {
                  if (user == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Log in to follow creators'),
                      ),
                    );
                    return;
                  }
                  try {
                    await store.toggle(creatorUid);
                  } catch (_) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Could not update follow status'),
                        ),
                      );
                    }
                  }
                },
          icon: Icon(
            isFollowing ? Icons.check_rounded : Icons.person_add_alt_1_rounded,
            size: 16,
          ),
          label: Text(isFollowing ? 'Following' : 'Follow'),
          style: OutlinedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            minimumSize: const Size(0, 36),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
        );
      },
    );
  }
}

class ViyouPublicProfilePage extends StatefulWidget {
  const ViyouPublicProfilePage({super.key, required this.profile});

  final UserProfile profile;

  @override
  State<ViyouPublicProfilePage> createState() => _ViyouPublicProfilePageState();
}

class ViyouConnectionsPage extends StatelessWidget {
  const ViyouConnectionsPage({
    super.key,
    required this.userId,
    required this.field,
  });

  final String userId;
  final String field;

  Future<List<Map<String, dynamic>>> _loadUsers() async {
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(userId)
        .get();
    final raw = profile.data()?[field];
    final ids = raw is List ? raw.whereType<String>().toList() : <String>[];
    final users = <Map<String, dynamic>>[];
    for (final id in ids) {
      final snapshot = await FirebaseFirestore.instance
          .collection('users')
          .doc(id)
          .get();
      if (snapshot.exists) users.add({'id': id, ...?snapshot.data()});
    }
    return users;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(field == 'followers' ? 'Followers' : 'Following'),
    ),
    body: FutureBuilder<List<Map<String, dynamic>>>(
      future: _loadUsers(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final users = snapshot.data ?? [];
        if (users.isEmpty) return const Center(child: Text('No users yet'));
        return ListView.separated(
          padding: const EdgeInsets.all(12),
          itemCount: users.length,
          separatorBuilder: (_, __) => const Divider(color: Colors.white12),
          itemBuilder: (context, index) {
            final data = users[index];
            final photo = data['photoURL'];
            return ListTile(
              leading: CircleAvatar(
                backgroundImage:
                    photo is String &&
                        (photo.startsWith('http://') ||
                            photo.startsWith('https://') ||
                            photo.startsWith('data:image/'))
                    ? (photo.startsWith('data:image/')
                          ? MemoryImage(
                              base64Decode(
                                photo.substring(photo.indexOf(',') + 1),
                              ),
                            )
                          : NetworkImage(photo))
                    : null,
                child: photo is String && photo.isNotEmpty
                    ? null
                    : const Icon(Icons.person),
              ),
              title: Text(
                '${data['name'] ?? data['username'] ?? 'Viyou user'}',
              ),
              subtitle: data['username'] == null
                  ? null
                  : Text('@${data['username']}'),
              onTap: () =>
                  _openCreatorProfilePage(context, '${data['id'] ?? ''}'),
            );
          },
        );
      },
    ),
  );
}

class _ViyouPublicProfilePageState extends State<ViyouPublicProfilePage> {
  bool following = false;
  int _section = 0;
  late Future<QuerySnapshot<Map<String, dynamic>>> _publicPlaylists;
  late Future<List<FlicksDramaPlaylist>> _publicDramaPlaylists;

  @override
  void initState() {
    super.initState();
    _loadFollowing();
    _publicPlaylists = FirebaseFirestore.instance
        .collection('playlists')
        .where('authorUid', isEqualTo: widget.profile.userId)
        .get();
    _publicDramaPlaylists = loadFlicksDramaPlaylists(
      authorUid: widget.profile.userId,
    );
  }

  Future<void> _loadFollowing() async {
    final current = FirebaseAuth.instance.currentUser;
    if (current == null || current.uid == widget.profile.userId) return;
    final snap = await FirebaseFirestore.instance
        .collection('users')
        .doc(current.uid)
        .get();
    if (!mounted) return;
    final store = _CreatorFollowStore.instance;
    store.syncFromUserDocument(current.uid, snap.data()?['following']);
    setState(() => following = store.isFollowing(widget.profile.userId));
  }

  Future<void> _toggleFollowing() async {
    final current = FirebaseAuth.instance.currentUser;
    if (current == null || widget.profile.userId.isEmpty) return;
    final store = _CreatorFollowStore.instance;
    await store.ensureLoaded();
    if (!mounted) return;
    final wasFollowing = store.isFollowing(widget.profile.userId);
    setState(() => following = !wasFollowing);
    try {
      await store.toggle(widget.profile.userId);
    } catch (_) {
      if (!mounted) return;
      setState(() => following = wasFollowing);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update follow status')),
      );
    }
  }

  Future<void> _markStoryAsSeen(String storyId) async {
    try {
      await _recordStoryView(storyId);
    } catch (error) {
      debugPrint('Could not record story view: $error');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not update story view')),
        );
      }
    }
  }

  Future<bool> _userHasActiveStory(String userId) async {
    if (userId.isEmpty) return false;
    final viewer = FirebaseAuth.instance.currentUser;
    if (viewer != null && viewer.uid != userId) {
      final authorProfile = await FirebaseFirestore.instance
          .collection('users')
          .doc(userId)
          .get();
      final privacyData = authorProfile.data() ?? const <String, dynamic>{};
      if (List<String>.from(
        privacyData['hiddenStoryFrom'] ?? const <dynamic>[],
      ).contains(viewer.uid)) {
        return false;
      }
    }
    final now = DateTime.now();
    final cutoff = now.subtract(const Duration(hours: 24));
    final stories = FirebaseFirestore.instance.collection('stories');
    final snapshots = await Future.wait([
      stories
          .where('authorUid', isEqualTo: userId)
          .where('timestamp', isGreaterThan: Timestamp.fromDate(cutoff))
          .orderBy('timestamp', descending: true)
          .limit(10)
          .get(),
      stories
          .where(
            'timestamp',
            isGreaterThanOrEqualTo: cutoff.toUtc().toIso8601String(),
          )
          .where('authorUid', isEqualTo: userId)
          .orderBy('timestamp', descending: true)
          .limit(10)
          .get(),
    ]);

    for (final snapshot in snapshots) {
      if (snapshot.docs.any((doc) {
        final timestampValue = doc.data()['timestamp'];
        final timestamp = timestampValue is Timestamp
            ? timestampValue.toDate()
            : DateTime.tryParse('$timestampValue');
        return timestamp != null && now.difference(timestamp).inHours <= 24;
      })) {
        return true;
      }
    }
    return false;
  }

  Future<void> _openStoryViewer(
    String authorUid,
    List<Map<String, dynamic>> stories, {
    int startIndex = 0,
  }) async {
    if (stories.isEmpty) return;
    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (_) => _StoryViewerDialog(
        authorUid: authorUid,
        stories: stories,
        initialIndex: startIndex,
        onStoryShown: (storyId) => unawaited(_markStoryAsSeen(storyId)),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isOwner =
        FirebaseAuth.instance.currentUser?.uid == widget.profile.userId;
    final profilePhoto = _creatorAvatarProvider(widget.profile.photoUrl);
    final blogs = widget.profile.postsList
        .where(
          (post) =>
              post.status == 'published' &&
              !post.isFlicker &&
              post.video == null,
        )
        .toList();
    final videos = widget.profile.postsList
        .where(
          (post) =>
              post.status == 'published' &&
              !post.isFlicker &&
              (post.video != null || post.youtubeUrl != null),
        )
        .toList();
    final flicks = widget.profile.postsList
        .where((post) => post.status == 'published' && post.isFlicker)
        .toList();
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          onPressed: () => Navigator.maybePop(context),
          icon: const Icon(Icons.arrow_back_rounded),
          tooltip: 'Back',
        ),
        title: const Text('Profile'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              GestureDetector(
                onTap: () async {
                  final hasStory = await _userHasActiveStory(
                    widget.profile.userId,
                  );
                  if (!hasStory) {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            ViyouPublicProfilePage(profile: widget.profile),
                      ),
                    );
                    return;
                  }

                  final choice = await showDialog<String>(
                    context: context,
                    builder: (_) => AlertDialog(
                      backgroundColor: const Color(0xff171717),
                      title: const Text('Open profile or story?'),
                      content: Text(
                        'This creator has an active story. Open story or profile?',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, 'profile'),
                          child: const Text('Profile'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(context, 'story'),
                          child: const Text('Story'),
                        ),
                      ],
                    ),
                  );

                  if (choice == 'story') {
                    final stories = await FirebaseFirestore.instance
                        .collection('stories')
                        .where('authorUid', isEqualTo: widget.profile.userId)
                        .orderBy('timestamp', descending: true)
                        .limit(20)
                        .get();
                    final items = stories.docs
                        .map((doc) => {'id': doc.id, ...doc.data()})
                        .toList();
                    if (items.isNotEmpty && mounted) {
                      await _openStoryViewer(
                        widget.profile.userId,
                        items,
                        startIndex: 0,
                      );
                    }
                    return;
                  }

                  if (!mounted) return;
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          ViyouPublicProfilePage(profile: widget.profile),
                    ),
                  );
                },
                child: CircleAvatar(
                  radius: 42,
                  backgroundImage: profilePhoto,
                  child: profilePhoto == null
                      ? Text(
                          widget.profile.name.isEmpty
                              ? '?'
                              : widget.profile.name[0].toUpperCase(),
                        )
                      : null,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            widget.profile.name.isEmpty
                                ? 'Viyou creator'
                                : widget.profile.name,
                            style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        if (widget.profile.isVerified)
                          const Padding(
                            padding: EdgeInsets.only(left: 5),
                            child: Icon(
                              Icons.verified_rounded,
                              color: Color(0xff1da1f2),
                              size: 19,
                            ),
                          ),
                      ],
                    ),
                    if (widget.profile.username.isNotEmpty)
                      Text(
                        '@${widget.profile.username}',
                        style: TextStyle(color: Colors.grey[500]),
                      ),
                    if (widget.profile.bio.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          widget.profile.bio,
                          style: TextStyle(color: Colors.grey[300]),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Text(
                      '${widget.profile.posts} Posts  •  ${widget.profile.followers} Followers${isOwner ? '  •  ${widget.profile.following} Following' : ''}',
                    ),
                    if (FirebaseAuth.instance.currentUser?.uid !=
                        widget.profile.userId)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: FilledButton(
                          onPressed: _toggleFollowing,
                          child: Text(following ? 'Following' : 'Follow'),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _publicTab(0, Icons.article_outlined, 'Blogs'),
                _publicTab(1, Icons.play_circle_outline, 'Videos'),
                _publicTab(2, Icons.bolt, 'Flicks'),
                _publicTab(3, Icons.video_library_rounded, 'Flicks Drama'),
                _publicTab(4, Icons.playlist_play_rounded, 'Playlists'),
              ],
            ),
          ),
          const SizedBox(height: 14),
          if (_section < 3)
            ...(_section == 0
                    ? blogs
                    : _section == 1
                    ? videos
                    : flicks)
                .map(
                  (post) => Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _PublicPostTile(blog: post),
                  ),
                ),
          if (_section == 3) _publicDramaSection(),
          if (_section == 4) _publicPlaylistSection(),
        ],
      ),
    );
  }

  Widget _publicTab(int value, IconData icon, String label) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: ChoiceChip(
      selected: _section == value,
      avatar: Icon(icon, size: 17),
      label: Text(label),
      selectedColor: const Color(0xfff59e0b),
      labelStyle: TextStyle(
        color: _section == value ? Colors.black : Colors.white,
        fontWeight: FontWeight.w700,
      ),
      onSelected: (_) => setState(() => _section = value),
    ),
  );

  Widget _publicDramaSection() => FutureBuilder<List<FlicksDramaPlaylist>>(
    future: _publicDramaPlaylists,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const Center(child: CircularProgressIndicator());
      }
      if (snapshot.hasError) {
        return const Center(child: Text('Could not load Flicks Drama'));
      }
      final playlists = snapshot.data ?? const <FlicksDramaPlaylist>[];
      if (playlists.isEmpty) {
        return const Center(child: Text('No Flicks Drama playlists'));
      }
      final columns = MediaQuery.sizeOf(context).width >= 700 ? 4 : 2;
      return GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: playlists.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: 12,
          mainAxisSpacing: 12,
          childAspectRatio: 0.62,
        ),
        itemBuilder: (context, index) {
          final playlist = playlists[index];
          return FlicksDramaPlaylistCard(
            playlist: playlist,
            onTap: () => Navigator.push<void>(
              context,
              MaterialPageRoute(
                builder: (_) => ViyouFlicksDramaPage(
                  playlists: playlists,
                  initialPlaylistId: playlist.id,
                ),
              ),
            ),
          );
        },
      );
    },
  );

  Widget _publicPlaylistSection() =>
      FutureBuilder<QuerySnapshot<Map<String, dynamic>>>(
        future: _publicPlaylists,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final docs =
              snapshot.data?.docs
                  .where((doc) => doc.data()['visibility'] == 'public')
                  .toList() ??
              [];
          if (docs.isEmpty)
            return const Center(child: Text('No public playlists'));
          return Column(
            children: docs.map((doc) {
              final data = doc.data();
              final ids = List<String>.from(data['items'] ?? const []);
              return Card(
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.playlist_play_rounded),
                  ),
                  title: Text('${data['name'] ?? 'Playlist'}'),
                  subtitle: Text('${ids.length} saved items'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ViyouPlaylistDetailPage(
                        title: '${data['name'] ?? 'Playlist'}',
                        itemIds: ids,
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          );
        },
      );
}

class ViyouPlaylistsPage extends StatefulWidget {
  const ViyouPlaylistsPage({super.key});

  @override
  State<ViyouPlaylistsPage> createState() => _ViyouPlaylistsPageState();
}

class _ViyouPlaylistsPageState extends State<ViyouPlaylistsPage> {
  late Future<QuerySnapshot<Map<String, dynamic>>?> _playlists;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    final user = FirebaseAuth.instance.currentUser;
    _playlists = user == null
        ? Future.value(null)
        : FirebaseFirestore.instance
              .collection('playlists')
              .where('authorUid', isEqualTo: user.uid)
              .get();
  }

  Future<void> _createPlaylist() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('New playlist'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Playlist name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty) return;
    await FirebaseFirestore.instance.collection('playlists').add({
      'authorUid': user.uid,
      'authorName':
          user.displayName ?? user.email?.split('@').first ?? 'Viyou creator',
      'name': name,
      'description': '',
      'visibility': 'public',
      'items': [],
      'createdAt': DateTime.now().toIso8601String(),
    });
    if (!mounted) return;
    setState(_reload);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Playlist created')));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Playlists')),
    floatingActionButton: FloatingActionButton.extended(
      onPressed: _createPlaylist,
      icon: const Icon(Icons.add),
      label: const Text('New playlist'),
    ),
    body: FutureBuilder<QuerySnapshot<Map<String, dynamic>>?>(
      future: _playlists,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final docs = snapshot.data?.docs ?? [];
        if (docs.isEmpty) {
          return const Center(child: Text('No playlists yet'));
        }
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
          itemCount: docs.length,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            final data = docs[index].data();
            final items = data['items'] is List
                ? (data['items'] as List).length
                : 0;
            return Card(
              child: ListTile(
                leading: const CircleAvatar(
                  child: Icon(Icons.playlist_play_rounded),
                ),
                title: Text('${data['name'] ?? 'Untitled playlist'}'),
                subtitle: Text(
                  '$items saved items  •  ${data['visibility'] ?? 'public'}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ViyouPlaylistDetailPage(
                      title: '${data['name'] ?? 'Playlist'}',
                      itemIds: List<String>.from(data['items'] ?? const []),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    ),
  );
}

class ViyouPlaylistDetailPage extends StatelessWidget {
  const ViyouPlaylistDetailPage({
    super.key,
    required this.title,
    required this.itemIds,
  });

  final String title;
  final List<String> itemIds;

  Future<List<BlogRecord>> _loadItems() async {
    final records = <BlogRecord>[];
    for (final id in itemIds) {
      final snapshot = await FirebaseFirestore.instance
          .collection('blogs')
          .doc(id)
          .get();
      if (snapshot.exists && snapshot.data() != null) {
        records.add(BlogRecord.fromMap(snapshot.id, snapshot.data()!));
      }
    }
    return records;
  }

  void _openItem(BuildContext context, BlogRecord post) {
    if (hasPlayableMediaSource(post.video) ||
        hasPlayableMediaSource(post.youtubeUrl)) {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: post)),
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (_) => Padding(
        padding: const EdgeInsets.all(22),
        child: ListView(
          shrinkWrap: true,
          children: [
            Text(
              post.title,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 10),
            Text(
              post.content.isEmpty ? 'No description available.' : post.content,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title)),
    body: FutureBuilder<List<BlogRecord>>(
      future: _loadItems(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final posts = snapshot.data ?? const <BlogRecord>[];
        if (posts.isEmpty)
          return const Center(child: Text('This playlist is empty'));
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
          itemCount: posts.length,
          separatorBuilder: (_, __) => const Divider(color: Colors.white12),
          itemBuilder: (context, index) {
            final post = posts[index];
            return ListTile(
              leading: Icon(
                post.isFlicker
                    ? Icons.bolt
                    : post.video != null
                    ? Icons.play_circle_outline
                    : Icons.article_outlined,
              ),
              title: Text(
                post.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text('${post.author}  •  ${post.category}'),
              trailing: const Icon(Icons.play_arrow_rounded),
              onTap: () => _openItem(context, post),
            );
          },
        );
      },
    ),
  );
}

class ViyouScheduledPage extends StatelessWidget {
  const ViyouScheduledPage({super.key});

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      return const Scaffold(
        body: Center(child: Text('Please login to view scheduled content')),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Scheduled content')),
      body: FutureBuilder<QuerySnapshot<Map<String, dynamic>>>(
        future: FirebaseFirestore.instance
            .collection('blogs')
            .where('authorUid', isEqualTo: user.uid)
            .limit(50)
            .get(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final posts =
              snapshot.data?.docs
                  .where((doc) => doc.data()['status'] == 'scheduled')
                  .map(BlogRecord.fromDocument)
                  .toList() ??
              [];
          if (posts.isEmpty)
            return const Center(child: Text('No scheduled content'));
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
            itemCount: posts.length,
            separatorBuilder: (_, __) => const Divider(color: Colors.white12),
            itemBuilder: (context, index) {
              final post = posts[index];
              return ListTile(
                leading: Icon(
                  post.isFlicker ? Icons.bolt : Icons.schedule_rounded,
                ),
                title: Text(post.title),
                subtitle: Text(
                  post.date.year == 1970
                      ? 'Scheduled'
                      : post.date.toLocal().toString(),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

Future<void> _recordSyncedWatchHistory(
  String blogId, {
  String? category,
}) async {
  final user = FirebaseAuth.instance.currentUser;
  if (user == null) return;
  try {
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    if (profile.data()?['historyPaused'] == true) return;
    await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .collection('watchHistory')
        .doc(blogId)
        .set({
          'blogId': blogId,
          if (category != null && category.isNotEmpty) 'category': category,
          'viewedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
  } catch (error) {
    debugPrint('Could not sync watch history: $error');
  }
}

class ViyouHistoryPage extends StatefulWidget {
  const ViyouHistoryPage({super.key});

  @override
  State<ViyouHistoryPage> createState() => _ViyouHistoryPageState();
}

class _ViyouHistoryPageState extends State<ViyouHistoryPage> {
  final Map<String, Future<_HistoryEntry?>> _entries = {};
  bool _busy = false;

  Future<_HistoryEntry?> _loadEntry(
    QueryDocumentSnapshot<Map<String, dynamic>> historyDocument,
  ) {
    final history = historyDocument.data();
    final blogId = '${history['blogId'] ?? historyDocument.id}';
    final viewedAt = history['viewedAt'];
    final cacheKey =
        '$blogId-${viewedAt is Timestamp ? viewedAt.microsecondsSinceEpoch : viewedAt}';
    return _entries.putIfAbsent(cacheKey, () async {
      final post = await FirebaseFirestore.instance
          .collection('blogs')
          .doc(blogId)
          .get();
      if (!post.exists) return null;
      final time = viewedAt is Timestamp
          ? viewedAt.toDate()
          : DateTime.tryParse('$viewedAt') ?? DateTime.now();
      return _HistoryEntry(
        blog: BlogRecord.fromMap(blogId, post.data() ?? const {}),
        viewedAt: time,
      );
    });
  }

  Future<void> _removeHistoryItem(String blogId) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .collection('watchHistory')
          .doc(blogId)
          .delete();
    } catch (error) {
      _showHistoryMessage('Could not remove history item: $error');
    }
  }

  Future<void> _clearHistory() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear all history?'),
        content: const Text(
          'This removes watched videos and Flicks from your synced history.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Clear all'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final reference = FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .collection('watchHistory');
      final snapshot = await reference.get();
      for (var start = 0; start < snapshot.docs.length; start += 450) {
        final batch = FirebaseFirestore.instance.batch();
        for (final document in snapshot.docs.skip(start).take(450)) {
          batch.delete(document.reference);
        }
        await batch.commit();
      }
      _entries.clear();
    } catch (error) {
      _showHistoryMessage('Could not clear history: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleHistoryPause(bool paused) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || _busy) return;
    setState(() => _busy = true);
    try {
      await FirebaseFirestore.instance.collection('users').doc(user.uid).set({
        'historyPaused': !paused,
      }, SetOptions(merge: true));
    } catch (error) {
      _showHistoryMessage('Could not update history setting: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showHistoryMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Watch History')),
        body: const Center(child: Text('Log in to view synced history')),
      );
    }
    final historyReference = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .collection('watchHistory');
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Watch History'),
          actions: [
            StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: FirebaseFirestore.instance
                  .collection('users')
                  .doc(user.uid)
                  .snapshots(),
              builder: (context, snapshot) {
                final paused = snapshot.data?.data()?['historyPaused'] == true;
                return IconButton(
                  onPressed: _busy ? null : () => _toggleHistoryPause(paused),
                  icon: Icon(
                    paused
                        ? Icons.play_circle_outline
                        : Icons.pause_circle_outline,
                  ),
                  tooltip: paused ? 'Resume history' : 'Pause history',
                );
              },
            ),
            IconButton(
              onPressed: _busy ? null : _clearHistory,
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: 'Clear all history',
            ),
          ],
          bottom: const TabBar(
            isScrollable: false,
            tabs: [
              Tab(text: 'All History'),
              Tab(text: 'Video History'),
              Tab(text: 'Flicks History'),
            ],
          ),
        ),
        body: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: historyReference
              .orderBy('viewedAt', descending: true)
              .limit(100)
              .snapshots(),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Text('Could not load history: ${snapshot.error}'),
              );
            }
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Center(child: CircularProgressIndicator());
            }
            final documents = snapshot.data?.docs ?? const [];
            if (documents.isEmpty) {
              return const TabBarView(
                children: [
                  _HistoryEmptyState(),
                  _HistoryEmptyState(),
                  _HistoryEmptyState(),
                ],
              );
            }
            return FutureBuilder<List<_HistoryEntry>>(
              future: Future.wait(documents.map(_loadEntry)).then(
                (entries) =>
                    entries.whereType<_HistoryEntry>().toList()
                      ..sort((a, b) => b.viewedAt.compareTo(a.viewedAt)),
              ),
              builder: (context, entriesSnapshot) {
                if (entriesSnapshot.connectionState ==
                    ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (entriesSnapshot.hasError) {
                  return Center(
                    child: Text(
                      'Could not load watched videos: ${entriesSnapshot.error}',
                    ),
                  );
                }
                final entries = entriesSnapshot.data ?? const <_HistoryEntry>[];
                return TabBarView(
                  children: [
                    _historyList(entries, null),
                    _historyList(entries, false),
                    _historyList(entries, true),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }

  Widget _historyList(List<_HistoryEntry> entries, bool? flicksOnly) {
    final filtered = entries.where((entry) {
      if (flicksOnly == null) {
        return entry.blog.isFlicker ||
            entry.blog.video != null ||
            entry.blog.youtubeUrl != null;
      }
      return flicksOnly
          ? entry.blog.isFlicker
          : !entry.blog.isFlicker &&
                (entry.blog.video != null || entry.blog.youtubeUrl != null);
    }).toList();
    if (filtered.isEmpty) {
      return _HistoryEmptyState(
        message: flicksOnly == true
            ? 'No Flicks in your history'
            : flicksOnly == false
            ? 'No videos in your history'
            : 'No watch history yet',
      );
    }

    final grouped = <DateTime, List<_HistoryEntry>>{};
    for (final entry in filtered) {
      final date = DateTime(
        entry.viewedAt.year,
        entry.viewedAt.month,
        entry.viewedAt.day,
      );
      grouped.putIfAbsent(date, () => []).add(entry);
    }
    final dates = grouped.keys.toList()..sort((a, b) => b.compareTo(a));
    final rows = <Widget>[];
    for (final date in dates) {
      rows.add(_HistoryDateHeader(date: date));
      for (final entry in grouped[date]!) {
        rows.add(_historyTile(entry));
      }
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 28),
      children: rows,
    );
  }

  Widget _historyTile(_HistoryEntry entry) {
    final blog = entry.blog;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(vertical: 4),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: SizedBox(
          width: 78,
          height: 54,
          child: blog.primaryImage != null
              ? Image.network(blog.primaryImage!, fit: BoxFit.cover)
              : ColoredBox(
                  color: const Color(0xff202020),
                  child: Icon(
                    blog.isFlicker
                        ? Icons.bolt_rounded
                        : Icons.play_arrow_rounded,
                    color: blog.isFlicker
                        ? const Color(0xffff0050)
                        : Colors.white,
                  ),
                ),
        ),
      ),
      title: Text(blog.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${blog.author}  •  ${_historyTime(entry.viewedAt)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: PopupMenuButton<String>(
        onSelected: (action) {
          if (action == 'remove') _removeHistoryItem(blog.id);
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'remove', child: Text('Remove from history')),
        ],
      ),
      onTap: () => Navigator.push<void>(
        context,
        MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: blog)),
      ),
    );
  }

  String _historyTime(DateTime time) =>
      '${time.hour % 12 == 0 ? 12 : time.hour % 12}:${time.minute.toString().padLeft(2, '0')} ${time.hour >= 12 ? 'PM' : 'AM'}';
}

class _HistoryEntry {
  const _HistoryEntry({required this.blog, required this.viewedAt});

  final BlogRecord blog;
  final DateTime viewedAt;
}

class _HistoryEmptyState extends StatelessWidget {
  const _HistoryEmptyState({this.message = 'No watch history yet'});

  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.history_rounded, size: 40, color: Colors.grey[600]),
        const SizedBox(height: 10),
        Text(message, style: TextStyle(color: Colors.grey[400])),
      ],
    ),
  );
}

class _HistoryDateHeader extends StatelessWidget {
  const _HistoryDateHeader({required this.date});

  final DateTime date;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final age = today.difference(date).inDays;
    final label = age == 0
        ? 'Today'
        : age == 1
        ? 'Yesterday'
        : age < 7
        ? const [
            'Monday',
            'Tuesday',
            'Wednesday',
            'Thursday',
            'Friday',
            'Saturday',
            'Sunday',
          ][date.weekday - 1]
        : '${date.day} ${const ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'][date.month - 1]} ${date.year}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 18, 2, 7),
      child: Text(
        label,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
    );
  }
}

class ViyouSettingsHubPage extends StatelessWidget {
  const ViyouSettingsHubPage({super.key, required this.onLogin});

  final Future<void> Function() onLogin;

  Future<void> _openPage(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri))
      await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Settings')),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(8, 8, 8, 12),
          child: Text(
            'Account',
            style: TextStyle(
              fontSize: 13,
              color: Colors.white60,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        Card(
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.edit_outlined)),
            title: const Text('Edit profile'),
            subtitle: const Text('Update your name, username and bio'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ViyouSettingsPage()),
            ),
          ),
        ),
        Card(
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.history_rounded)),
            title: const Text('Watch History'),
            subtitle: const Text('Videos and Flicks you have watched'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const ViyouHistoryPage()),
            ),
          ),
        ),
        Card(
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.insights_rounded)),
            title: const Text('Creator Studio'),
            subtitle: const Text('Views, content, promotions and wallet'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const ViyouStudioDashboardPage(),
              ),
            ),
          ),
        ),
        Card(
          child: ListTile(
            leading: Icon(
              FirebaseAuth.instance.currentUser == null
                  ? Icons.login_rounded
                  : Icons.logout_rounded,
            ),
            title: Text(
              FirebaseAuth.instance.currentUser == null ? 'Login' : 'Logout',
            ),
            subtitle: Text(
              FirebaseAuth.instance.currentUser == null
                  ? 'Sync your profile and content'
                  : 'Sign out of this account',
            ),
            onTap: () async {
              if (FirebaseAuth.instance.currentUser == null) {
                await onLogin();
              } else {
                await FirebaseAuth.instance.signOut();
                if (context.mounted) Navigator.pop(context);
              }
            },
          ),
        ),
        const SizedBox(height: 20),
        const Padding(
          padding: EdgeInsets.fromLTRB(8, 8, 8, 12),
          child: Text(
            'Viyou',
            style: TextStyle(
              fontSize: 13,
              color: Colors.white60,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        _link(
          context,
          Icons.info_outline,
          'About Viyou',
          'https://viyou.in/about-us.html',
        ),
        _link(
          context,
          Icons.shield_outlined,
          'Privacy Policy',
          'https://viyou.in/privacy.html',
        ),
        _link(
          context,
          Icons.description_outlined,
          'Terms of Service',
          'https://viyou.in/terms.html',
        ),
        _link(
          context,
          Icons.account_balance_outlined,
          'Monetization Policy',
          'https://viyou.in/monetization-policy.html',
        ),
        _link(
          context,
          Icons.mail_outline,
          'Contact Us',
          'https://viyou.in/contact-us.html',
        ),
        _link(
          context,
          Icons.campaign_outlined,
          'Advertise with Us',
          'https://viyou.in/advertise.html',
        ),
      ],
    ),
  );

  Widget _link(BuildContext context, IconData icon, String title, String url) =>
      Card(
        child: ListTile(
          leading: Icon(icon),
          title: Text(title),
          trailing: const Icon(Icons.open_in_new, size: 19),
          onTap: () => _openPage(url),
        ),
      );
}

class ViyouSettingsPage extends StatefulWidget {
  const ViyouSettingsPage({super.key});

  @override
  State<ViyouSettingsPage> createState() => _ViyouSettingsPageState();
}

class _ViyouSettingsPageState extends State<ViyouSettingsPage> {
  final _name = TextEditingController();
  final _username = TextEditingController();
  final _bio = TextEditingController();
  final _hiddenStorySearch = TextEditingController();
  final _restrictedSearch = TextEditingController();
  bool _loading = true;
  bool _saving = false;
  bool _hideStorySearchBusy = false;
  bool _restrictedSearchBusy = false;
  bool _accountActionBusy = false;
  String? _loadError;
  String _savedUsername = '';
  List<Map<String, dynamic>> _hiddenStoryUsers = [];
  List<Map<String, dynamic>> _restrictedUsers = [];
  List<Map<String, dynamic>> _hiddenStoryResults = [];
  List<Map<String, dynamic>> _restrictedResults = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    _username.dispose();
    _bio.dispose();
    _hiddenStorySearch.dispose();
    _restrictedSearch.dispose();
    super.dispose();
  }

  List<String> _userIds(dynamic value) =>
      value is List ? value.whereType<String>().toSet().toList() : <String>[];

  Future<List<Map<String, dynamic>>> _loadUserProfiles(
    List<String> userIds,
  ) async {
    final snapshots = await Future.wait(
      userIds.map(
        (uid) => FirebaseFirestore.instance.collection('users').doc(uid).get(),
      ),
    );
    return [
      for (final snapshot in snapshots)
        if (snapshot.exists) {'uid': snapshot.id, ...?snapshot.data()},
    ];
  }

  Future<void> _load() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();
      final data = snap.data() ?? {};
      final hiddenIds = _userIds(data['hiddenStoryFrom']);
      final restrictedIds = _userIds(data['blockedUsers']);
      final profiles = await Future.wait([
        _loadUserProfiles(hiddenIds),
        _loadUserProfiles(restrictedIds),
      ]);
      if (!mounted) return;
      setState(() {
        _name.text = '${data['name'] ?? user.displayName ?? ''}';
        _username.text = '${data['username'] ?? ''}';
        _bio.text = '${data['bio'] ?? ''}';
        _savedUsername = _username.text.trim().toLowerCase();
        _hiddenStoryUsers = profiles[0];
        _restrictedUsers = profiles[1];
        _loadError = null;
        _loading = false;
      });
    } on FirebaseException catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = error.message ?? 'Could not load your account settings.';
        _loading = false;
      });
    }
  }

  Future<void> _save() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final name = _name.text.trim();
    final username = _username.text.trim();
    final usernameLower = username.toLowerCase();
    if (name.isEmpty) {
      _showSettingsMessage('Display name is required.');
      return;
    }
    if (username.isEmpty || username.length > 30) {
      _showSettingsMessage(
        username.isEmpty
            ? 'Unique ID is required.'
            : 'Unique ID can be at most 30 characters.',
      );
      return;
    }
    setState(() => _saving = true);
    try {
      if (usernameLower != _savedUsername &&
          !await _isUsernameAvailable(username, user.uid)) {
        _showSettingsMessage('That Unique ID is already taken.');
        return;
      }
      await user.updateDisplayName(name);
      await FirebaseFirestore.instance.collection('users').doc(user.uid).set({
        'name': name,
        'username': username,
        'usernameLower': usernameLower,
        'bio': _bio.text.trim(),
        'email': user.email,
      }, SetOptions(merge: true));
      if (!mounted) return;
      setState(() => _savedUsername = usernameLower);
      _showSettingsMessage('Profile saved.');
    } on FirebaseAuthException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not update your profile.');
    } on FirebaseException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not save your profile.');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _searchPrivacyUsers(
    String term, {
    required bool hideStories,
  }) async {
    final normalized = term
        .trim()
        .replaceFirst(RegExp(r'^@'), '')
        .toLowerCase();
    if (normalized.length < 2) {
      setState(() {
        if (hideStories) {
          _hiddenStoryResults = [];
        } else {
          _restrictedResults = [];
        }
      });
      return;
    }
    setState(() {
      if (hideStories) {
        _hideStorySearchBusy = true;
      } else {
        _restrictedSearchBusy = true;
      }
    });
    try {
      final searchTerms = <String>{normalized, '@$normalized'};
      final snapshots = await Future.wait(
        searchTerms.map(
          (prefix) => FirebaseFirestore.instance
              .collection('users')
              .where('usernameLower', isGreaterThanOrEqualTo: prefix)
              .where('usernameLower', isLessThanOrEqualTo: '$prefix\uf8ff')
              .limit(10)
              .get(),
        ),
      );
      final selectedIds = (hideStories ? _hiddenStoryUsers : _restrictedUsers)
          .map((profile) => profile['uid'] as String)
          .toSet();
      final currentUid = FirebaseAuth.instance.currentUser?.uid;
      final results = <String, Map<String, dynamic>>{};
      for (final snapshot in snapshots) {
        for (final document in snapshot.docs) {
          if (document.id == currentUid || selectedIds.contains(document.id)) {
            continue;
          }
          results[document.id] = {'uid': document.id, ...document.data()};
        }
      }
      if (!mounted) return;
      setState(() {
        final matches = results.values.take(10).toList();
        if (hideStories) {
          _hiddenStoryResults = matches;
        } else {
          _restrictedResults = matches;
        }
      });
    } on FirebaseException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not search for users.');
    } finally {
      if (mounted) {
        setState(() {
          if (hideStories) {
            _hideStorySearchBusy = false;
          } else {
            _restrictedSearchBusy = false;
          }
        });
      }
    }
  }

  Future<void> _updatePrivacyUser(
    String uid, {
    required bool hideStories,
    required bool add,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || uid == user.uid) return;
    final userRef = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid);
    final targetRef = FirebaseFirestore.instance.collection('users').doc(uid);
    try {
      if (hideStories) {
        await userRef.update({
          'hiddenStoryFrom': add
              ? FieldValue.arrayUnion([uid])
              : FieldValue.arrayRemove([uid]),
        });
      } else {
        final batch = FirebaseFirestore.instance.batch();
        batch.update(userRef, {
          'blockedUsers': add
              ? FieldValue.arrayUnion([uid])
              : FieldValue.arrayRemove([uid]),
          if (add) 'following': FieldValue.arrayRemove([uid]),
        });
        final target = await targetRef.get();
        if (target.exists) {
          batch.update(targetRef, {
            'blockedBy': add
                ? FieldValue.arrayUnion([user.uid])
                : FieldValue.arrayRemove([user.uid]),
            if (add) 'followers': FieldValue.arrayRemove([user.uid]),
          });
        }
        await batch.commit();
      }

      final target = await targetRef.get();
      if (!mounted) return;
      setState(() {
        final list = hideStories ? _hiddenStoryUsers : _restrictedUsers;
        list.removeWhere((profile) => profile['uid'] == uid);
        if (add && target.exists) {
          list.add({'uid': uid, ...?target.data()});
        }
        final results = hideStories ? _hiddenStoryResults : _restrictedResults;
        results.removeWhere((profile) => profile['uid'] == uid);
      });
      _showSettingsMessage(
        add
            ? (hideStories
                  ? 'User added to hidden stories.'
                  : 'User restricted.')
            : (hideStories
                  ? 'User removed from hidden stories.'
                  : 'Restriction removed.'),
      );
    } on FirebaseException catch (error) {
      _showSettingsMessage(
        error.message ?? 'Could not update privacy settings.',
      );
    }
  }

  Widget _privacySection({required String title, required bool hideStories}) {
    final controller = hideStories ? _hiddenStorySearch : _restrictedSearch;
    final users = hideStories ? _hiddenStoryUsers : _restrictedUsers;
    final results = hideStories ? _hiddenStoryResults : _restrictedResults;
    final isSearching = hideStories
        ? _hideStorySearchBusy
        : _restrictedSearchBusy;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: controller,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (value) =>
                        _searchPrivacyUsers(value, hideStories: hideStories),
                    decoration: const InputDecoration(
                      labelText: 'Search by Unique ID',
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Search users',
                  onPressed: isSearching
                      ? null
                      : () => _searchPrivacyUsers(
                          controller.text,
                          hideStories: hideStories,
                        ),
                  icon: isSearching
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.search),
                ),
              ],
            ),
            for (final profile in results)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(
                  backgroundImage:
                      profile['photoURL'] is String &&
                          (profile['photoURL'] as String).isNotEmpty
                      ? NetworkImage(profile['photoURL'] as String)
                      : null,
                  child:
                      profile['photoURL'] is String &&
                          (profile['photoURL'] as String).isNotEmpty
                      ? null
                      : const Icon(Icons.person_outline),
                ),
                title: Text('${profile['name'] ?? 'User'}'),
                subtitle: Text('@${profile['username'] ?? 'unknown'}'),
                trailing: IconButton(
                  tooltip: hideStories
                      ? 'Hide stories from user'
                      : 'Restrict user',
                  onPressed: () => _updatePrivacyUser(
                    profile['uid'] as String,
                    hideStories: hideStories,
                    add: true,
                  ),
                  icon: const Icon(Icons.add_circle_outline),
                ),
              ),
            const Divider(),
            Text(
              users.isEmpty ? 'No selected users' : 'Selected users',
              style: TextStyle(color: Colors.grey[400]),
            ),
            for (final profile in users)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('${profile['name'] ?? 'User'}'),
                subtitle: Text('@${profile['username'] ?? 'unknown'}'),
                trailing: IconButton(
                  tooltip: hideStories ? 'Remove user' : 'Unrestrict user',
                  onPressed: () => _updatePrivacyUser(
                    profile['uid'] as String,
                    hideStories: hideStories,
                    add: false,
                  ),
                  icon: const Icon(Icons.remove_circle_outline),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _showSettingsMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<bool> _reauthenticate(User user) async {
    if (user.providerData.any(
      (provider) => provider.providerId == 'password',
    )) {
      final passwordController = TextEditingController();
      final password = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Verify your identity'),
          content: TextField(
            controller: passwordController,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Current password'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, passwordController.text),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      passwordController.dispose();
      if (password == null || password.isEmpty || user.email == null) {
        return false;
      }
      await user.reauthenticateWithCredential(
        EmailAuthProvider.credential(email: user.email!, password: password),
      );
      return true;
    }

    if (user.providerData.any(
      (provider) => provider.providerId == 'google.com',
    )) {
      await GoogleSignIn.instance.initialize();
      final googleUser = await GoogleSignIn.instance.authenticate();
      final idToken = googleUser.authentication.idToken;
      if (idToken == null) {
        _showSettingsMessage(
          'Google could not verify your account. Try again.',
        );
        return false;
      }
      await user.reauthenticateWithCredential(
        GoogleAuthProvider.credential(idToken: idToken),
      );
      return true;
    }

    _showSettingsMessage(
      'Re-authentication is not available for this sign-in provider.',
    );
    return false;
  }

  Future<void> _changePassword() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    if (!user.providerData.any(
      (provider) => provider.providerId == 'password',
    )) {
      _showSettingsMessage(
        'This account uses social sign-in. Manage its password with that provider.',
      );
      return;
    }
    final currentPassword = TextEditingController();
    final newPassword = TextEditingController();
    final confirmPassword = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Change password'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: currentPassword,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Current password'),
            ),
            TextField(
              controller: newPassword,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'New password'),
            ),
            TextField(
              controller: confirmPassword,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Confirm new password',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Update password'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      currentPassword.dispose();
      newPassword.dispose();
      confirmPassword.dispose();
      return;
    }
    final currentValue = currentPassword.text;
    final newValue = newPassword.text;
    final confirmValue = confirmPassword.text;
    currentPassword.dispose();
    newPassword.dispose();
    confirmPassword.dispose();
    if (newValue.length < 6) {
      _showSettingsMessage('Password must be at least 6 characters.');
      return;
    }
    if (newValue != confirmValue) {
      _showSettingsMessage('New passwords do not match.');
      return;
    }
    if (currentValue.isEmpty || user.email == null) {
      _showSettingsMessage('Enter your current password and try again.');
      return;
    }

    setState(() => _accountActionBusy = true);
    try {
      await user.reauthenticateWithCredential(
        EmailAuthProvider.credential(
          email: user.email!,
          password: currentValue,
        ),
      );
      await user.updatePassword(newValue);
      _showSettingsMessage('Password updated successfully.');
    } on FirebaseAuthException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not update your password.');
    } finally {
      if (mounted) setState(() => _accountActionBusy = false);
    }
  }

  Future<void> _deleteAccount() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete account?'),
        content: const Text(
          'This permanently deletes your Viyou login and profile. Content you have posted may remain visible.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _accountActionBusy = true);
    try {
      if (!await _reauthenticate(user)) return;
      await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .delete();
      await user.delete();
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } on FirebaseAuthException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not delete your account.');
    } on FirebaseException catch (error) {
      _showSettingsMessage(error.message ?? 'Could not delete your profile.');
    } on GoogleSignInException catch (error) {
      _showSettingsMessage(error.description ?? 'Google verification failed.');
    } finally {
      if (mounted) setState(() => _accountActionBusy = false);
    }
  }

  Future<void> _createPlaylist() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final controller = TextEditingController();
    final create = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Create playlist'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'Playlist name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (create == true && controller.text.trim().isNotEmpty) {
      await FirebaseFirestore.instance.collection('playlists').add({
        'authorUid': user.uid,
        'authorName': _name.text.trim(),
        'name': controller.text.trim(),
        'description': '',
        'visibility': 'public',
        'items': [],
        'createdAt': DateTime.now().toIso8601String(),
      });
    }
    controller.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Settings')),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : _loadError != null
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_loadError!),
                  const SizedBox(height: 12),
                  FilledButton.tonal(
                    onPressed: () {
                      setState(() {
                        _loading = true;
                        _loadError = null;
                      });
                      _load();
                    },
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          )
        : ListView(
            padding: const EdgeInsets.all(18),
            children: [
              const Text(
                'Edit profile',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              TextField(
                controller: _name,
                enabled: !_saving,
                decoration: const InputDecoration(labelText: 'Display name'),
              ),
              TextField(
                controller: _username,
                enabled: !_saving,
                decoration: const InputDecoration(labelText: 'Unique ID'),
              ),
              TextField(
                controller: _bio,
                enabled: !_saving,
                maxLines: 3,
                decoration: const InputDecoration(labelText: 'Bio'),
              ),
              const SizedBox(height: 18),
              FilledButton(
                onPressed: _saving ? null : _save,
                child: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Save profile'),
              ),
              const SizedBox(height: 24),
              const Text(
                'Privacy controls',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              _privacySection(
                title: 'Hide stories from specific users',
                hideStories: true,
              ),
              _privacySection(title: 'Restricted accounts', hideStories: false),
              const SizedBox(height: 20),
              const Text(
                'Account security',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              ListTile(
                leading: const Icon(Icons.lock_outline),
                title: const Text('Change password'),
                subtitle: const Text('Verify your current password first'),
                enabled: !_accountActionBusy,
                onTap: _changePassword,
              ),
              ListTile(
                leading: const Icon(
                  Icons.delete_outline,
                  color: Colors.redAccent,
                ),
                title: const Text('Delete account'),
                subtitle: const Text(
                  'Permanently remove your login and profile',
                ),
                enabled: !_accountActionBusy,
                onTap: _deleteAccount,
              ),
              const SizedBox(height: 20),
              const Text(
                'Playlists',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              FilledButton.icon(
                onPressed: _createPlaylist,
                icon: const Icon(Icons.playlist_add),
                label: const Text('Create playlist'),
              ),
            ],
          ),
  );
}

class ViyouCreatorStudioPage extends StatelessWidget {
  const ViyouCreatorStudioPage({super.key});

  Future<Map<String, dynamic>> _load() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return {};
    final snap = await FirebaseFirestore.instance
        .collection('blogs')
        .where('authorUid', isEqualTo: user.uid)
        .get();
    var views = 0;
    var longViews = 0;
    var flickViews = 0;
    for (final doc in snap.docs) {
      final data = doc.data();
      final count = (data['views'] as num?)?.toInt() ?? 0;
      views += count;
      if (data['isFlicker'] == true)
        flickViews += count;
      else if (data['video'] != null || data['youtubeUrl'] != null)
        longViews += count;
    }
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final followers = ((profile.data()?['followers'] as List?)?.length ?? 0);
    return {
      'posts': snap.size,
      'views': views,
      'longViews': longViews,
      'flickViews': flickViews,
      'followers': followers,
      'wallet': profile.data()?['walletBalance'] ?? 0,
    };
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Creator Studio')),
    body: FutureBuilder<Map<String, dynamic>>(
      future: _load(),
      builder: (context, snapshot) {
        final data = snapshot.data ?? {};
        if (snapshot.connectionState == ConnectionState.waiting)
          return const Center(child: CircularProgressIndicator());
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'Overview',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 16),
            _stat('Total views', data['views'] ?? 0, Icons.visibility_outlined),
            _stat(
              'Long video views',
              data['longViews'] ?? 0,
              Icons.play_circle_outline,
            ),
            _stat('Flicks views', data['flickViews'] ?? 0, Icons.bolt),
            _stat('Followers', data['followers'] ?? 0, Icons.people_outline),
            _stat(
              'Published content',
              data['posts'] ?? 0,
              Icons.video_library_outlined,
            ),
            _stat(
              'Wallet balance',
              '₹${data['wallet'] ?? 0}',
              Icons.account_balance_wallet_outlined,
            ),
            const SizedBox(height: 18),
            const Text(
              'Content, monetization, promotions and payment data are read from the same Firebase project as the website.',
              style: TextStyle(color: Colors.white60),
            ),
          ],
        );
      },
    ),
  );

  Widget _stat(String title, Object value, IconData icon) => Card(
    color: const Color(0xff101010),
    child: ListTile(
      leading: Icon(icon, color: const Color(0xfff59e0b)),
      title: Text(title),
      trailing: Text(
        '$value',
        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
      ),
    ),
  );
}

class ViyouStudioDashboardPage extends StatefulWidget {
  const ViyouStudioDashboardPage({super.key});

  @override
  State<ViyouStudioDashboardPage> createState() =>
      _ViyouStudioDashboardPageState();
}

class _ViyouStudioDashboardPageState extends State<ViyouStudioDashboardPage> {
  int _section = 0;
  String _contentFilter = 'all';
  String _defaultContentCategory = 'Others';
  bool _savingDefaultCategory = false;
  late Future<Map<String, dynamic>> _dashboardFuture;
  static const List<String> _promoCategories = [
    'Entertainment',
    'Music',
    'Vlogs',
    'Gaming',
    'Education',
    'Sports',
    'News & Politics',
    'Science & Technology',
    'Fashion & Beauty',
    'Comedy',
    'Travel & Events',
    'Food',
    'Devotional',
    'Gym & Fitness',
    'Health',
    'Podcasts',
    'Others',
  ];

  @override
  void initState() {
    super.initState();
    _dashboardFuture = _loadDashboard();
  }

  Future<Map<String, dynamic>> _loadDashboard() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw StateError('Sign in to open Creator Studio.');
    }
    final firestore = FirebaseFirestore.instance;
    final results = await Future.wait([
      firestore
          .collection('blogs')
          .where('authorUid', isEqualTo: user.uid)
          .get(),
      firestore.collection('users').doc(user.uid).get(),
      firestore.collection('settings').doc('monetization').get(),
      firestore.collection('settings').doc('promotions').get(),
      firestore
          .collection('promotions')
          .where('uid', isEqualTo: user.uid)
          .where('status', isEqualTo: 'approved')
          .get(),
      firestore
          .collection('playlists')
          .where('authorUid', isEqualTo: user.uid)
          .where('type', isEqualTo: 'flicks-drama')
          .get(),
    ]);
    final posts = results[0] as QuerySnapshot<Map<String, dynamic>>;
    final profile = results[1] as DocumentSnapshot<Map<String, dynamic>>;
    final monetization = results[2] as DocumentSnapshot<Map<String, dynamic>>;
    final promotionsSettings =
        results[3] as DocumentSnapshot<Map<String, dynamic>>;
    final activePromotionDocs =
        results[4] as QuerySnapshot<Map<String, dynamic>>;
    final dramaPlaylists = results[5] as QuerySnapshot<Map<String, dynamic>>;
    final profileData = profile.data() ?? const <String, dynamic>{};
    final savedCategory = profileData['defaultContentCategory'];
    _defaultContentCategory = _promoCategories.contains(savedCategory)
        ? savedCategory as String
        : 'Others';
    final creatorPosts = posts.docs
        .where((post) => post.data()['status'] != 'draft')
        .toList();
    var views = 0;
    var longViews = 0;
    var flickViews = 0;
    var adViews = 0;
    var dramaViews = 0;
    var dramaAdViews = 0;
    var dramaAdRevenue = 0.0;
    for (final playlist in dramaPlaylists.docs) {
      final data = playlist.data();
      dramaViews += (data['flicksDramaViews'] as num?)?.toInt() ?? 0;
      dramaAdViews += (data['flicksDramaAdViews'] as num?)?.toInt() ?? 0;
      dramaAdRevenue += (data['flicksDramaAdRevenue'] as num?)?.toDouble() ?? 0;
    }
    for (final post in creatorPosts) {
      final data = post.data();
      final count = (data['views'] as num?)?.toInt() ?? 0;
      views += count;
      adViews += (data['adImpressions'] as num?)?.toInt() ?? 0;
      if (data['isFlicker'] == true) flickViews += count;
      if (data['video'] != null || data['youtubeUrl'] != null)
        longViews += count;
    }
    final now = DateTime.now();
    final activePromotions = activePromotionDocs.docs
        .where((promotion) {
          final data = promotion.data();
          final expiry = data['promoExpiry'];
          if (expiry == null) {
            final type = data['type'];
            final served = (data['impressions_served'] as num?)?.toInt() ?? 0;
            final goal = (data['impressions_goal'] as num?)?.toInt() ?? 1;
            return (type == 'preroll' ||
                    type == 'blog_ad' ||
                    type == 'flicks_drama_ad') &&
                served < goal;
          }
          final expiryDate = expiry is Timestamp
              ? expiry.toDate()
              : DateTime.tryParse('$expiry');
          return expiryDate != null && expiryDate.isAfter(now);
        })
        .map((promotion) => promotion.data())
        .toList();
    return {
      'posts': creatorPosts.length,
      'views': views,
      'longViews': longViews,
      'flickViews': flickViews,
      'dramaViews': dramaViews,
      'dramaAdViews': dramaAdViews,
      'dramaAdRevenue': dramaAdRevenue,
      'dramaPlaylistDocs': dramaPlaylists.docs,
      'adViews': adViews,
      'followers': (profileData['followers'] as List?)?.length ?? 0,
      'wallet': profileData['walletBalance'] ?? 0,
      'postDocs': creatorPosts,
      'profile': profileData,
      'paymentHistory': profileData['paymentHistory'] is List
          ? profileData['paymentHistory']
          : const [],
      'monetization': monetization.data() ?? const <String, dynamic>{},
      'promotions': promotionsSettings.data() ?? const <String, dynamic>{},
      'activePromotions': activePromotions,
    };
  }

  Future<void> _saveDefaultContentCategory() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw StateError('Sign in to update your default content category.');
    }
    setState(() => _savingDefaultCategory = true);
    try {
      await FirebaseFirestore.instance.collection('users').doc(user.uid).set({
        'defaultContentCategory': _defaultContentCategory,
      }, SetOptions(merge: true));
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Default category saved.')));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save default category: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _savingDefaultCategory = false);
    }
  }

  Future<List<String>> _compressGalleryImages(List<XFile> files) async {
    final compressed = <String>[];
    for (final file in files) {
      final decoded = img.decodeImage(await file.readAsBytes());
      if (decoded == null) continue;
      final resized = img.copyResize(decoded, width: 1200);
      var quality = 90;
      List<int> bytes = img.encodeJpg(resized, quality: quality);
      while (bytes.length > 200000 && quality > 12) {
        quality -= 5;
        bytes = img.encodeJpg(resized, quality: quality);
      }
      if (bytes.length <= 200000) {
        compressed.add('data:image/jpeg;base64,${base64Encode(bytes)}');
      }
    }
    return compressed;
  }

  Future<String?> _compressSingleImage(XFile file) async {
    final decoded = img.decodeImage(await file.readAsBytes());
    if (decoded == null) return null;
    final resized = img.copyResize(decoded, width: 1200);
    var quality = 90;
    List<int> bytes = img.encodeJpg(resized, quality: quality);
    while (bytes.length > 200000 && quality > 12) {
      quality -= 5;
      bytes = img.encodeJpg(resized, quality: quality);
    }
    return bytes.length <= 200000
        ? 'data:image/jpeg;base64,${base64Encode(bytes)}'
        : null;
  }

  Future<void> requestPromotion() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    final settings = await FirebaseFirestore.instance
        .collection('settings')
        .doc('promotions')
        .get();
    final promoSettings = settings.data() ?? const <String, dynamic>{};
    final pricing = Map<String, dynamic>.from(
      promoSettings['pricing'] ?? const {},
    );
    final baseHours = (pricing['baseHours'] as num?)?.toInt() ?? 50;
    final tier4 = (pricing['tier4'] as num?)?.toInt() ?? 50;
    final tier3 = (pricing['tier3'] as num?)?.toInt() ?? 70;
    final tier2 = (pricing['tier2'] as num?)?.toInt() ?? 80;
    final tier1 = (pricing['tier1'] as num?)?.toInt() ?? 100;
    final upiId = '${promoSettings['upiId'] ?? 'himanshusainiaggarwal@okaxis'}';
    final qrCodeUrl = '${promoSettings['qrCodeUrl'] ?? ''}';
    final prerollRate = (promoSettings['prerollRate'] as num?)?.toInt() ?? 100;
    final blogAdRate = (promoSettings['blogAdRate'] as num?)?.toInt() ?? 100;
    final dramaSkip5Rate =
        (promoSettings['flicksDramaSkip5Rate'] as num?)?.toInt() ?? 300;
    final dramaSkip10Rate =
        (promoSettings['flicksDramaSkip10Rate'] as num?)?.toInt() ?? 400;

    String selectedTab = 'infeed';
    final titleCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    final utrCtrl = TextEditingController();
    final hoursCtrl = TextEditingController(text: '$baseHours');
    final budgetCtrl = TextEditingController(text: '$prerollRate');
    final dramaBudgetCtrl = TextEditingController(text: '$dramaSkip5Rate');
    final categories = <String>[];
    final inFeedImages = <String>[];
    XFile? prerollVideo;
    XFile? blogVideo;
    XFile? dramaAdVideo;
    XFile? paymentScreenshot;
    int selectedTier = 4;
    int dramaSkipAfter = 5;
    var totalAmount = tier4;
    StateSetter? updateDialog;

    Future<void> pickInFeedImages() async {
      final picker = ImagePicker();
      final files = await picker.pickMultiImage();
      if (files.isEmpty) return;
      if (files.length > 5) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Select between 1 and 5 images only')),
          );
        }
        return;
      }
      final compressed = await _compressGalleryImages(files);
      if (compressed.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Images could not be compressed under 200 KB'),
            ),
          );
        }
        return;
      }
      inFeedImages.clear();
      inFeedImages.addAll(compressed);
    }

    Future<void> pickVideoFor(String mode) async {
      final file = await ImagePicker().pickVideo(source: ImageSource.gallery);
      if (file == null) return;
      final size = await file.length();
      final maxSize = mode == 'preroll'
          ? 1 * 1024 * 1024
          : mode == 'blogad'
          ? 50 * 1024 * 1024
          : null;
      if (maxSize != null && size > maxSize) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                mode == 'preroll'
                    ? 'Pre-roll videos must be 1 MB or smaller'
                    : 'Blog ad videos must be 50 MB or smaller',
              ),
            ),
          );
        }
        return;
      }
      if (mode == 'preroll') {
        prerollVideo = file;
      } else if (mode == 'blogad') {
        blogVideo = file;
      } else {
        final controller = kIsWeb
            ? VideoPlayerController.networkUrl(Uri.parse(file.path))
            : VideoPlayerController.file(File(file.path));
        try {
          await controller.initialize();
          if (!isValidFlicksDramaAdVideo(
            controller.value.duration,
            controller.value.aspectRatio,
          )) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'Flicks Drama ads must be vertical and no longer than 3 minutes',
                  ),
                ),
              );
            }
            return;
          }
          dramaAdVideo = file;
        } catch (error) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Could not validate ad video: $error')),
            );
          }
          return;
        } finally {
          await controller.dispose();
        }
      }
      updateDialog?.call(() {});
    }

    int totalPriceFromCurrentTab() {
      if (selectedTab == 'infeed') {
        final tierPrice = switch (selectedTier) {
          3 => tier3,
          2 => tier2,
          1 => tier1,
          _ => tier4,
        };
        final hours = int.tryParse(hoursCtrl.text) ?? baseHours;
        totalAmount = tierPrice * ((hours / baseHours).ceil());
      } else if (selectedTab == 'preroll') {
        final budget = int.tryParse(budgetCtrl.text) ?? prerollRate;
        totalAmount = budget;
      } else if (selectedTab == 'dramaad') {
        totalAmount = int.tryParse(dramaBudgetCtrl.text) ?? dramaSkip5Rate;
      } else {
        final budget = int.tryParse(budgetCtrl.text) ?? blogAdRate;
        totalAmount = budget;
      }
      return totalAmount;
    }

    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) {
          updateDialog = setState;
          final activeTabStyle = BoxDecoration(
            color: const Color(0xfff59e0b),
            borderRadius: BorderRadius.circular(8),
          );
          final inertTabStyle = BoxDecoration(
            color: const Color(0xff1a1a1a),
            borderRadius: BorderRadius.circular(8),
          );

          return AlertDialog(
            backgroundColor: const Color(0xff101010),
            title: const Text('Promote Product Ad'),
            content: SizedBox(
              width: 560,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: GestureDetector(
                            onTap: () => setState(() => selectedTab = 'infeed'),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                vertical: 10,
                                horizontal: 12,
                              ),
                              decoration: selectedTab == 'infeed'
                                  ? activeTabStyle
                                  : inertTabStyle,
                              child: const Text(
                                'In-Feed Ad',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GestureDetector(
                            onTap: () =>
                                setState(() => selectedTab = 'preroll'),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                vertical: 10,
                                horizontal: 12,
                              ),
                              decoration: selectedTab == 'preroll'
                                  ? activeTabStyle
                                  : inertTabStyle,
                              child: const Text(
                                'Pre-Roll',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GestureDetector(
                            onTap: () => setState(() => selectedTab = 'blogad'),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                vertical: 10,
                                horizontal: 12,
                              ),
                              decoration: selectedTab == 'blogad'
                                  ? activeTabStyle
                                  : inertTabStyle,
                              child: const Text(
                                'Blog Ad',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GestureDetector(
                            onTap: () =>
                                setState(() => selectedTab = 'dramaad'),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                vertical: 10,
                                horizontal: 8,
                              ),
                              decoration: selectedTab == 'dramaad'
                                  ? activeTabStyle
                                  : inertTabStyle,
                              child: const Text(
                                'Flicks Drama',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (selectedTab == 'infeed') ...[
                      TextField(
                        controller: titleCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Ad title / product name',
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: pickInFeedImages,
                          icon: const Icon(Icons.image_outlined),
                          label: Text(
                            inFeedImages.isEmpty
                                ? 'Select 1-5 images'
                                : '${inFeedImages.length} image(s) selected',
                          ),
                        ),
                      ),
                      if (inFeedImages.isNotEmpty)
                        Container(
                          margin: const EdgeInsets.only(top: 12),
                          child: SizedBox(
                            height: 90,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: inFeedImages.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(width: 8),
                              itemBuilder: (context, index) => ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Image.memory(
                                  base64Decode(
                                    inFeedImages[index].split(',').last,
                                  ),
                                  width: 110,
                                  height: 90,
                                  fit: BoxFit.cover,
                                ),
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: urlCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Target URL',
                        ),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<int>(
                        value: selectedTier,
                        decoration: const InputDecoration(
                          labelText: 'Promotion frequency',
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 4,
                            child: Text('Every 4th post (₹50 / 50 Hrs)'),
                          ),
                          DropdownMenuItem(
                            value: 3,
                            child: Text('Every 3rd post (₹70 / 50 Hrs)'),
                          ),
                          DropdownMenuItem(
                            value: 2,
                            child: Text('Every 2nd post (₹80 / 50 Hrs)'),
                          ),
                          DropdownMenuItem(
                            value: 1,
                            child: Text('Every 1st post (₹100 / 50 Hrs)'),
                          ),
                        ],
                        onChanged: (value) =>
                            setState(() => selectedTier = value ?? 4),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: hoursCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {
                          totalPriceFromCurrentTab();
                        }),
                        decoration: InputDecoration(
                          labelText: 'Duration (Hours) - Minimum $baseHours',
                        ),
                      ),
                    ] else if (selectedTab == 'preroll') ...[
                      TextField(
                        controller: titleCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Ad title / product name',
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: () => pickVideoFor('preroll'),
                          icon: const Icon(Icons.play_circle_outline),
                          label: Text(
                            prerollVideo == null
                                ? 'Select pre-roll video'
                                : 'Video selected',
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: urlCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Target URL',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: budgetCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {
                          totalPriceFromCurrentTab();
                        }),
                        decoration: const InputDecoration(
                          labelText: 'Budget amount (₹)',
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Target categories (max 5)',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: _promoCategories.map((category) {
                          final selected = categories.contains(category);
                          return ChoiceChip(
                            label: Text(category),
                            selected: selected,
                            onSelected: (_) {
                              setState(() {
                                if (selected) {
                                  categories.remove(category);
                                } else {
                                  if (categories.length < 5)
                                    categories.add(category);
                                }
                              });
                            },
                          );
                        }).toList(),
                      ),
                    ] else if (selectedTab == 'blogad') ...[
                      TextField(
                        controller: titleCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Ad title / product name',
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: () => pickVideoFor('blogad'),
                          icon: const Icon(Icons.article_outlined),
                          label: Text(
                            blogVideo == null
                                ? 'Select blog ad video'
                                : 'Video selected',
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: urlCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Target URL',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: budgetCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {
                          totalPriceFromCurrentTab();
                        }),
                        decoration: const InputDecoration(
                          labelText: 'Budget amount (₹)',
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Target categories (max 5)',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: _promoCategories.map((category) {
                          final selected = categories.contains(category);
                          return ChoiceChip(
                            label: Text(category),
                            selected: selected,
                            onSelected: (_) {
                              setState(() {
                                if (selected) {
                                  categories.remove(category);
                                } else {
                                  if (categories.length < 5)
                                    categories.add(category);
                                }
                              });
                            },
                          );
                        }).toList(),
                      ),
                    ] else ...[
                      TextField(
                        controller: titleCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Ad title / product name',
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: () => pickVideoFor('dramaad'),
                          icon: const Icon(Icons.video_library_outlined),
                          label: Text(
                            dramaAdVideo == null
                                ? 'Select vertical ad video (up to 3 minutes)'
                                : 'Drama ad video selected',
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<int>(
                        value: dramaSkipAfter,
                        decoration: const InputDecoration(
                          labelText: 'Skip after',
                        ),
                        items: const [
                          DropdownMenuItem(value: 5, child: Text('5 seconds')),
                          DropdownMenuItem(
                            value: 10,
                            child: Text('10 seconds'),
                          ),
                        ],
                        onChanged: (value) => setState(() {
                          dramaSkipAfter = value ?? 5;
                          final previousRate = dramaSkipAfter == 5
                              ? dramaSkip10Rate
                              : dramaSkip5Rate;
                          if ((int.tryParse(dramaBudgetCtrl.text) ??
                                  dramaSkip5Rate) ==
                              previousRate) {
                            dramaBudgetCtrl.text =
                                '${dramaSkipAfter == 5 ? dramaSkip5Rate : dramaSkip10Rate}';
                          }
                        }),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: urlCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Target URL (optional)',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: dramaBudgetCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {
                          totalPriceFromCurrentTab();
                        }),
                        decoration: InputDecoration(
                          labelText:
                              'Budget amount (₹) • ₹${dramaSkipAfter == 5 ? dramaSkip5Rate : dramaSkip10Rate} per 1,000 impressions',
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xff161616),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: const Color(0xfff59e0b).withOpacity(0.4),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          const Text(
                            'Total Payable Amount',
                            style: TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '₹${totalPriceFromCurrentTab()}',
                            style: const TextStyle(
                              fontSize: 30,
                              fontWeight: FontWeight.w900,
                              color: Color(0xff10b981),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xff181818),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Text(
                            upiId,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          if (qrCodeUrl.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: SizedBox(
                                width: 150,
                                height: 150,
                                child: Image.network(
                                  qrCodeUrl,
                                  fit: BoxFit.contain,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: utrCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Transaction ID / UTR number',
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final screenshot = await ImagePicker().pickImage(
                          source: ImageSource.gallery,
                        );
                        if (screenshot != null) paymentScreenshot = screenshot;
                      },
                      icon: const Icon(Icons.upload_file_outlined),
                      label: const Text('Attach payment screenshot (optional)'),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () async {
                  final title = titleCtrl.text.trim();
                  final url = urlCtrl.text.trim();
                  final utr = utrCtrl.text.trim();
                  final parsedUrl = Uri.tryParse(url);
                  if (title.isEmpty ||
                      (url.isNotEmpty &&
                          (parsedUrl == null ||
                              !parsedUrl.hasScheme ||
                              !{'http', 'https'}.contains(parsedUrl.scheme))) ||
                      (selectedTab != 'dramaad' && url.isEmpty) ||
                      utr.length < 5) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Enter a title, valid http(s) URL and valid transaction ID',
                        ),
                      ),
                    );
                    return;
                  }
                  if (selectedTab == 'infeed' &&
                      (int.tryParse(hoursCtrl.text) ?? 0) < baseHours) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          'Promotion duration must be at least $baseHours hours',
                        ),
                      ),
                    );
                    return;
                  }
                  if (selectedTab != 'infeed' &&
                      selectedTab != 'dramaad' &&
                      (int.tryParse(budgetCtrl.text) ?? 0) < 10) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Minimum promotion budget is ₹10'),
                      ),
                    );
                    return;
                  }
                  if (selectedTab == 'infeed' && inFeedImages.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Please select 1 to 5 images for the in-feed ad',
                        ),
                      ),
                    );
                    return;
                  }
                  if ((selectedTab == 'preroll' || selectedTab == 'blogad') &&
                      categories.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Select up to 5 target categories'),
                      ),
                    );
                    return;
                  }
                  if (selectedTab == 'preroll' && prerollVideo == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Select a pre-roll ad video'),
                      ),
                    );
                    return;
                  }
                  if (selectedTab == 'blogad' && blogVideo == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Select a blog ad video')),
                    );
                    return;
                  }
                  if (selectedTab == 'dramaad' && dramaAdVideo == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Select a vertical Flicks Drama ad video',
                        ),
                      ),
                    );
                    return;
                  }
                  if (selectedTab == 'dramaad' &&
                      (int.tryParse(dramaBudgetCtrl.text) ?? 0) < 10) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Minimum promotion budget is ₹10'),
                      ),
                    );
                    return;
                  }
                  Navigator.pop(dialogContext, true);
                },
                child: const Text('Submit request'),
              ),
            ],
          );
        },
      ),
    );

    if (result != true) {
      titleCtrl.dispose();
      urlCtrl.dispose();
      utrCtrl.dispose();
      hoursCtrl.dispose();
      budgetCtrl.dispose();
      dramaBudgetCtrl.dispose();
      return;
    }

    try {
      final campaignTitle = titleCtrl.text.trim();
      final targetUrl = urlCtrl.text.trim();
      final utr = utrCtrl.text.trim();
      final campaignType = switch (selectedTab) {
        'infeed' => 'external',
        'preroll' => 'preroll',
        'blogad' => 'blog_ad',
        'dramaad' => 'flicks_drama_ad',
        _ => 'external',
      };

      var requestPayload = <String, dynamic>{
        'uid': user.uid,
        'title': campaignTitle,
        'type': campaignType,
        'targetUrl': targetUrl,
        'price': totalAmount,
        'utr': utr,
        'paymentScreenshot': paymentScreenshot == null
            ? null
            : await _compressSingleImage(paymentScreenshot!),
        'status': 'pending',
        'timestamp': FieldValue.serverTimestamp(),
      };

      if (selectedTab == 'infeed') {
        final compressedGallery = await _compressGalleryImages(
          inFeedImages
              .map(
                (image) => XFile.fromData(base64Decode(image.split(',').last)),
              )
              .toList(),
        );
        requestPayload.addAll({
          'mediaType': 'image',
          'mediaGallery': compressedGallery,
          'mediaData': compressedGallery.first,
          'frequency': selectedTier,
          'hours': int.tryParse(hoursCtrl.text) ?? baseHours,
        });
      } else if (selectedTab == 'dramaad') {
        final budget = int.tryParse(dramaBudgetCtrl.text) ?? dramaSkip5Rate;
        requestPayload.addAll({
          'mediaType': 'video',
          'targetUrl': targetUrl,
          'skipAfter': dramaSkipAfter,
          'ratePerThousand': dramaSkipAfter == 5
              ? dramaSkip5Rate
              : dramaSkip10Rate,
          'impressions_goal':
              ((budget /
                          (dramaSkipAfter == 5
                              ? dramaSkip5Rate
                              : dramaSkip10Rate)) *
                      1000)
                  .floor(),
          'impressions_served': 0,
          'budget': budget,
          'mediaData': await _uploadPromotionVideo(
            user.uid,
            dramaAdVideo!,
            'flicks_drama_ad',
          ),
        });
      } else {
        final budget =
            int.tryParse(budgetCtrl.text) ??
            (selectedTab == 'preroll' ? prerollRate : blogAdRate);
        requestPayload.addAll({
          'targetCategories': categories,
          'impressions_goal':
              ((budget /
                          (selectedTab == 'preroll'
                              ? prerollRate
                              : blogAdRate)) *
                      1000)
                  .floor(),
          'impressions_served': 0,
          'budget': budget,
        });
        if (selectedTab == 'preroll' && prerollVideo != null) {
          requestPayload['mediaType'] = 'video';
          requestPayload['mediaData'] = await _uploadPromotionVideo(
            user.uid,
            prerollVideo!,
            'preroll',
          );
        }
        if (selectedTab == 'blogad' && blogVideo != null) {
          requestPayload['mediaType'] = 'video';
          requestPayload['mediaData'] = await _uploadPromotionVideo(
            user.uid,
            blogVideo!,
            'blog_ad',
          );
        }
      }

      await FirebaseFirestore.instance
          .collection('promotions')
          .add(requestPayload);
      if (mounted) {
        _showStudioMessage('Promotion request sent for admin review');
      }
    } on FirebaseException catch (error) {
      if (mounted) {
        _showStudioMessage(
          'Promotion request failed: ${error.message ?? error.code}',
        );
      }
    } finally {
      titleCtrl.dispose();
      urlCtrl.dispose();
      utrCtrl.dispose();
      hoursCtrl.dispose();
      budgetCtrl.dispose();
      dramaBudgetCtrl.dispose();
    }
  }

  Future<String> _uploadPromotionVideo(
    String uid,
    XFile video,
    String campaignType,
  ) async {
    final safeName = video.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final extension = safeName.split('.').last.toLowerCase();
    final contentType = extension == 'webm' ? 'video/webm' : 'video/mp4';
    final reference = FirebaseStorage.instance.ref().child(
      'user_promotions/$uid/${DateTime.now().millisecondsSinceEpoch}_${campaignType}_$safeName',
    );
    final uploaded = await reference.putData(
      await video.readAsBytes(),
      SettableMetadata(contentType: contentType),
    );
    return uploaded.ref.getDownloadURL();
  }

  void _showStudioMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= 980;
    return Scaffold(
      backgroundColor: const Color(0xff050505),
      body: SafeArea(
        child: FutureBuilder<Map<String, dynamic>>(
          future: _dashboardFuture,
          builder: (context, snapshot) {
            final isLoading =
                snapshot.connectionState == ConnectionState.waiting;
            final hasError = snapshot.hasError;
            final data = snapshot.data ?? const <String, dynamic>{};
            final posts =
                (data['postDocs']
                    as List<QueryDocumentSnapshot<Map<String, dynamic>>>? ??
                const []);

            final sidebar = Container(
              width: isWide ? 260 : null,
              padding: EdgeInsets.all(isWide ? 16 : 12),
              decoration: BoxDecoration(
                color: const Color(0xff0d0d0d),
                border: isWide
                    ? const Border(right: BorderSide(color: Color(0xff1f1f1f)))
                    : const Border(
                        bottom: BorderSide(color: Color(0xff1f1f1f)),
                      ),
              ),
              child: isWide
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: const [
                            Icon(
                              Icons.auto_awesome_rounded,
                              color: Color(0xfff59e0b),
                            ),
                            SizedBox(width: 8),
                            Text(
                              'Viyou Studio',
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 24),
                        _studioNavItem(0, Icons.dashboard_outlined, 'Overview'),
                        _studioNavItem(
                          1,
                          Icons.video_library_outlined,
                          'Content',
                        ),
                        _studioNavItem(
                          2,
                          Icons.wallet_outlined,
                          'Monetization',
                        ),
                        _studioNavItem(
                          3,
                          Icons.campaign_outlined,
                          'Promotions',
                        ),
                        _studioNavItem(
                          4,
                          Icons.receipt_long_outlined,
                          'Payments',
                        ),
                        const Spacer(),
                        FilledButton.icon(
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.arrow_back_rounded),
                          label: const Text('Back to profile'),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: const [
                            Icon(
                              Icons.auto_awesome_rounded,
                              color: Color(0xfff59e0b),
                            ),
                            SizedBox(width: 8),
                            Text(
                              'Viyou Studio',
                              style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 62,
                          child: ListView(
                            scrollDirection: Axis.horizontal,
                            children: [
                              _studioNavItem(
                                0,
                                Icons.dashboard_outlined,
                                'Overview',
                              ),
                              _studioNavItem(
                                1,
                                Icons.video_library_outlined,
                                'Content',
                              ),
                              _studioNavItem(
                                2,
                                Icons.wallet_outlined,
                                'Monetization',
                              ),
                              _studioNavItem(
                                3,
                                Icons.campaign_outlined,
                                'Promotions',
                              ),
                              _studioNavItem(
                                4,
                                Icons.receipt_long_outlined,
                                'Payments',
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: () => Navigator.pop(context),
                            icon: const Icon(Icons.arrow_back_rounded),
                            label: const Text('Back to profile'),
                          ),
                        ),
                      ],
                    ),
            );

            final content = Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(18, 18, 18, 40),
                children: [
                  const Text(
                    'Creator workspace',
                    style: TextStyle(
                      color: Color(0xfff59e0b),
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.2,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Creator Studio',
                    style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Overview, content performance, monetization, promotions and payments.',
                    style: TextStyle(color: Colors.white60),
                  ),
                  const SizedBox(height: 18),
                  if (isLoading)
                    const Center(child: CircularProgressIndicator())
                  else if (hasError)
                    _studioSectionCard(
                      title: 'Unable to load Studio data',
                      content: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${snapshot.error}',
                            style: const TextStyle(color: Colors.white60),
                          ),
                          const SizedBox(height: 16),
                          FilledButton(
                            onPressed: () => setState(
                              () => _dashboardFuture = _loadDashboard(),
                            ),
                            child: const Text('Try again'),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    if (_section == 0) _overview(data, posts),
                    if (_section == 1) _content(data, posts),
                    if (_section == 2) _monetization(data),
                    if (_section == 3) _promotionsPanel(data),
                    if (_section == 4) _payments(data),
                  ],
                ],
              ),
            );

            return isWide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [sidebar, content],
                  )
                : Column(children: [sidebar, content]);
          },
        ),
      ),
    );
  }

  Widget _studioNavItem(int value, IconData icon, String label) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Material(
      color: _section == value ? const Color(0xfff59e0b) : Colors.transparent,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _section = value),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(
            children: [
              Icon(
                icon,
                size: 18,
                color: _section == value ? Colors.black : Colors.white,
              ),
              const SizedBox(width: 10),
              Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _section == value ? Colors.black : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _studioStatCard(String title, String value, IconData icon) =>
      Container(
        width: 220,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xff101010),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xff202020)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: const Color(0xfff59e0b)),
            const SizedBox(height: 14),
            Text(
              title,
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
            const SizedBox(height: 6),
            Text(
              value,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
          ],
        ),
      );

  Widget _overview(
    Map<String, dynamic> data,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> posts,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _studioSectionCard(
        title: 'Default content category',
        content: Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                initialValue: _defaultContentCategory,
                decoration: const InputDecoration(
                  labelText: 'Category for new content',
                ),
                items: _promoCategories
                    .map(
                      (category) => DropdownMenuItem(
                        value: category,
                        child: Text(category),
                      ),
                    )
                    .toList(),
                onChanged: _savingDefaultCategory
                    ? null
                    : (category) {
                        if (category != null) {
                          setState(() => _defaultContentCategory = category);
                        }
                      },
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(
              onPressed: _savingDefaultCategory
                  ? null
                  : _saveDefaultContentCategory,
              child: _savingDefaultCategory
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Save'),
            ),
          ],
        ),
      ),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          _studioStatCard(
            'Total views',
            '${data['views'] ?? 0}',
            Icons.visibility_outlined,
          ),
          _studioStatCard(
            'Ad views',
            '${data['adViews'] ?? 0}',
            Icons.play_circle_outline,
          ),
          _studioStatCard(
            'Long video views',
            '${data['longViews'] ?? 0}',
            Icons.video_library_outlined,
          ),
          _studioStatCard(
            'Flicks views',
            '${data['flickViews'] ?? 0}',
            Icons.bolt_rounded,
          ),
          _studioStatCard(
            'Flicks Drama views',
            '${data['dramaViews'] ?? 0}',
            Icons.video_library_rounded,
          ),
          _studioStatCard(
            'Drama ad views',
            '${data['dramaAdViews'] ?? 0}',
            Icons.campaign_outlined,
          ),
          _studioStatCard(
            'Drama ad revenue',
            '₹${(data['dramaAdRevenue'] as num?)?.toStringAsFixed(2) ?? '0.00'}',
            Icons.currency_rupee_rounded,
          ),
          _studioStatCard(
            'Followers',
            '${data['followers'] ?? 0}',
            Icons.people_outline,
          ),
          _studioStatCard(
            'Revenue tier',
            '${data['profile']?['revenueTier'] ?? 'Not eligible'}',
            Icons.trending_up_rounded,
          ),
        ],
      ),
      const SizedBox(height: 18),
      _studioSectionCard(
        title: 'Monetization Status',
        content: _metricRow(
          'Status',
          data['profile']?['isMonetized'] == true ? 'Active' : 'Not eligible',
        ),
      ),
      const SizedBox(height: 18),
      _studioSectionCard(
        title: 'Growth Analytics',
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _metricRow(
              'Estimated earnings',
              '₹${data['profile']?['estimatedEarnings'] ?? 0}',
            ),
            const SizedBox(height: 8),
            _metricRow('Wallet balance', '₹${data['wallet'] ?? 0}'),
          ],
        ),
      ),
      _studioSectionCard(
        title: 'Active Promotions',
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _activePromotionList(data['activePromotions'] as List? ?? const []),
          ],
        ),
      ),
      _contentPerformancePreview(posts),
    ],
  );

  Widget _activePromotionList(List promotions) {
    if (promotions.isEmpty) {
      return const Text(
        'No active promotions.',
        style: TextStyle(color: Colors.white60),
      );
    }
    return Column(
      children: promotions.map((promotion) {
        final item = promotion as Map<String, dynamic>;
        return ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(
            Icons.campaign_outlined,
            color: Color(0xffa855f7),
          ),
          title: Text('${item['title'] ?? 'Promotion'}'),
          subtitle: Text('${item['type'] ?? 'Campaign'}'),
          trailing: Text(
            '${item['status'] ?? 'approved'}',
            style: const TextStyle(color: Color(0xff10b981)),
          ),
        );
      }).toList(),
    );
  }

  Widget _contentPerformancePreview(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> posts,
  ) => _studioSectionCard(
    title: 'Content Performance',
    content: posts.isEmpty
        ? const Text('No content found.')
        : Column(
            children: posts.take(5).map((post) {
              final item = post.data();
              final likes = item['likes'] is List
                  ? (item['likes'] as List).length
                  : (item['likes'] as num?)?.toInt() ?? 0;
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  item['isFlicker'] == true
                      ? Icons.bolt_rounded
                      : item['video'] != null || item['youtubeUrl'] != null
                      ? Icons.play_circle_outline
                      : Icons.article_outlined,
                  color: const Color(0xfff59e0b),
                ),
                title: Text(
                  '${item['title'] ?? 'Untitled'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${item['views'] ?? 0} views • $likes likes',
                  style: const TextStyle(color: Colors.white60),
                ),
              );
            }).toList(),
          ),
  );

  Widget _content(
    Map<String, dynamic> data,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> posts,
  ) {
    final filteredPosts = posts.where((post) {
      final item = post.data();
      switch (_contentFilter) {
        case 'video':
          return item['isFlicker'] != true &&
              (item['video'] != null || item['youtubeUrl'] != null);
        case 'flick':
          return item['isFlicker'] == true;
        case 'blog':
          return item['isFlicker'] != true &&
              item['video'] == null &&
              item['youtubeUrl'] == null;
        default:
          return true;
      }
    }).toList();
    return _studioSectionCard(
      title: 'Content Performance',
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _contentFilter,
            decoration: const InputDecoration(labelText: 'Filter content'),
            items: const [
              DropdownMenuItem(value: 'all', child: Text('All Content')),
              DropdownMenuItem(value: 'video', child: Text('Long Videos')),
              DropdownMenuItem(value: 'flick', child: Text('Flicks')),
              DropdownMenuItem(
                value: 'drama',
                child: Text('Flicks Drama Playlists'),
              ),
              DropdownMenuItem(value: 'blog', child: Text('Blogs')),
            ],
            onChanged: (value) {
              if (value != null) setState(() => _contentFilter = value);
            },
          ),
          const SizedBox(height: 12),
          if (_contentFilter == 'drama')
            _dramaPerformanceList(data)
          else if (filteredPosts.isEmpty)
            const Text('No content found for this filter.')
          else
            ...filteredPosts.map((post) {
              final item = post.data();
              final likes = item['likes'] is List
                  ? (item['likes'] as List).length
                  : (item['likes'] as num?)?.toInt() ?? 0;
              final comments = item['comments'] is List
                  ? (item['comments'] as List).length
                  : (item['comments'] as num?)?.toInt() ?? 0;
              return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xff101010),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: const Color(0xff1a1a1a),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        item['isFlicker'] == true
                            ? Icons.bolt_rounded
                            : Icons.video_library_outlined,
                        color: const Color(0xfff59e0b),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${item['title'] ?? 'Untitled'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${item['date'] ?? ''} • ${item['views'] ?? 0} views • ${item['adImpressions'] ?? 0} ad views',
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '$likes likes',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xffff0050),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '$comments comments',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.white60,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            }),
        ],
      ),
    );
  }

  Widget _dramaPerformanceList(Map<String, dynamic> data) {
    final rawPlaylists = data['dramaPlaylistDocs'] as List? ?? const [];
    final playlists = rawPlaylists
        .whereType<QueryDocumentSnapshot<Map<String, dynamic>>>()
        .where((playlist) => playlist.data()['status'] == 'published')
        .toList();
    if (playlists.isEmpty) {
      return const Text('No Flicks Drama playlists found.');
    }
    return Column(
      children: playlists.map((playlist) {
        final item = playlist.data();
        return ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(
            Icons.video_library_rounded,
            color: Color(0xfff59e0b),
          ),
          title: Text('${item['name'] ?? 'Flicks Drama playlist'}'),
          subtitle: Text(
            '${item['episodeCount'] ?? 0} episodes • ${item['flicksDramaViews'] ?? 0} views • ${item['flicksDramaAdViews'] ?? 0} ad views',
          ),
          trailing: Text(
            '₹${((item['flicksDramaAdRevenue'] as num?)?.toDouble() ?? 0).toStringAsFixed(2)}',
            style: const TextStyle(
              color: Color(0xff34d399),
              fontWeight: FontWeight.w700,
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _monetization(Map<String, dynamic> data) => _studioSectionCard(
    title: 'Monetization overview',
    content: Column(
      children: [
        _metricRow(
          'Active status',
          data['profile']?['isMonetized'] == true ? 'Active' : 'Not eligible',
        ),
        const SizedBox(height: 12),
        _metricRow(
          'Estimated earnings',
          '₹${data['profile']?['estimatedEarnings'] ?? 0}',
        ),
        const SizedBox(height: 12),
        _metricRow('Wallet balance', '₹${data['wallet'] ?? 0}'),
      ],
    ),
  );

  Widget _promotionsPanel(Map<String, dynamic> data) => _studioSectionCard(
    title: 'Promotions',
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Active promotions',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        _activePromotionList(data['activePromotions'] as List? ?? const []),
        const SizedBox(height: 18),
        _promotionTypeRow(
          Icons.view_stream_outlined,
          'In-feed ads',
          'Appear between feed posts.',
        ),
        _promotionTypeRow(
          Icons.article_outlined,
          'Blog ads',
          'Appear inside blog reading flow.',
        ),
        _promotionTypeRow(
          Icons.play_circle_outline,
          'Pre-roll video ads',
          'Play before eligible long videos.',
        ),
        _promotionTypeRow(
          Icons.video_collection_outlined,
          'Flicks Drama ads',
          'Vertical ads between drama episodes with a 5- or 10-second skip setting.',
        ),
      ],
    ),
  );

  Widget _payments(Map<String, dynamic> data) {
    final history = data['paymentHistory'] as List? ?? const [];
    return _studioSectionCard(
      title: 'Payment history',
      content: history.isEmpty
          ? const Text('No payments yet')
          : Column(
              children: history
                  .map(
                    (item) => Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.symmetric(
                        vertical: 10,
                        horizontal: 12,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xff101010),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${item['type'] ?? 'Payment'}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '${item['date'] ?? ''}',
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Text(
                            '₹${item['amount'] ?? 0}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              color: Color(0xff10b981),
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                  .toList(),
            ),
    );
  }

  Widget _studioSectionCard({required String title, required Widget content}) =>
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        margin: const EdgeInsets.only(bottom: 18),
        decoration: BoxDecoration(
          color: const Color(0xff101010),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xff1a1a1a)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 14),
            content,
          ],
        ),
      );

  Widget _metricRow(String label, String value) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(label, style: const TextStyle(color: Colors.white60)),
      Text(value, style: const TextStyle(fontWeight: FontWeight.w700)),
    ],
  );

  Widget _promotionTypeRow(IconData icon, String title, String subtitle) =>
      Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: const Color(0xff161616),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(icon, color: const Color(0xfff59e0b)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
}

class _PublicPostTile extends StatelessWidget {
  const _PublicPostTile({required this.blog});
  final BlogRecord blog;

  @override
  Widget build(BuildContext context) {
    final media = blog.primaryImage;
    return Card(
      child: ListTile(
        leading: SizedBox(
          width: 58,
          height: 58,
          child: media != null
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _PublicMediaPreview(source: media),
                )
              : Icon(blog.isFlicker ? Icons.bolt : Icons.article_outlined),
        ),
        title: Text(blog.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text('${blog.category}  •  ${blog.author}'),
        trailing: Icon(
          blog.video != null || blog.youtubeUrl != null
              ? Icons.play_arrow_rounded
              : Icons.chevron_right,
        ),
        onTap: () {
          if (hasPlayableMediaSource(blog.video) ||
              hasPlayableMediaSource(blog.youtubeUrl)) {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: blog)),
            );
          } else {
            showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              backgroundColor: const Color(0xff151515),
              builder: (_) => Padding(
                padding: const EdgeInsets.all(20),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    if (blog.imageSources.isNotEmpty)
                      _BlogImageCarousel(images: blog.imageSources),
                    const SizedBox(height: 16),
                    Text(
                      blog.title,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      blog.content.isEmpty
                          ? 'No description available.'
                          : blog.content,
                    ),
                  ],
                ),
              ),
            );
          }
        },
      ),
    );
  }
}

class _PublicMediaPreview extends StatelessWidget {
  const _PublicMediaPreview({required this.source});

  final String source;

  @override
  Widget build(BuildContext context) {
    if (source.startsWith('data:image/')) {
      final comma = source.indexOf(',');
      if (comma > 0) {
        return Image.memory(
          base64Decode(source.substring(comma + 1)),
          fit: BoxFit.cover,
        );
      }
    }
    return Image.network(source, fit: BoxFit.cover);
  }
}

class BlogComments extends StatefulWidget {
  const BlogComments({super.key, required this.blog});
  final BlogRecord blog;

  @override
  State<BlogComments> createState() => _BlogCommentsState();
}

class _BlogCommentsState extends State<BlogComments> {
  final _input = TextEditingController();
  final Map<String, TextEditingController> _replyInputs = {};
  final Set<String> _expandedReplies = {};
  List<Map<String, dynamic>> _comments = [];
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    _loadComments();
  }

  Future<void> _loadComments() async {
    final snap = await FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.blog.id)
        .get();
    final raw = snap.data()?['comments'];
    if (mounted)
      setState(
        () => _comments = raw is List
            ? raw.map((item) => Map<String, dynamic>.from(item as Map)).toList()
            : [],
      );
  }

  Future<void> _addComment() async {
    final user = FirebaseAuth.instance.currentUser;
    final text = _input.text.trim();
    if (user == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Login to comment on this video')),
      );
      return;
    }
    if (text.isEmpty) return;
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final comment = {
      'id': DateTime.now().millisecondsSinceEpoch.toString(),
      'author': profile.data()?['name'] ?? user.displayName ?? 'User',
      'userUid': user.uid,
      'photo': profile.data()?['photoURL'] ?? user.photoURL,
      'text': text,
      'date': DateTime.now().toIso8601String(),
      'likes': [],
      'replies': [],
    };
    await FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.blog.id)
        .update({
          'comments': FieldValue.arrayUnion([comment]),
        });
    _input.clear();
    if (mounted)
      setState(() {
        _comments = [..._comments, comment];
        _expanded = true;
      });
  }

  Future<void> _saveComments() async {
    await FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.blog.id)
        .update({'comments': _comments});
  }

  Future<void> _toggleCommentLike(Map<String, dynamic> comment) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Login to like comments')));
      return;
    }
    final likes = List<String>.from(comment['likes'] ?? const <String>[]);
    if (likes.contains(user.uid)) {
      likes.remove(user.uid);
    } else {
      likes.add(user.uid);
    }
    setState(() => comment['likes'] = likes);
    await _saveComments();
  }

  Future<void> _addReply(Map<String, dynamic> comment) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Login to reply')));
      return;
    }
    final commentId = '${comment['id'] ?? ''}';
    final input = _replyInputs[commentId];
    final text = input?.text.trim() ?? '';
    if (text.isEmpty) return;
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final replies = List<Map<String, dynamic>>.from(
      (comment['replies'] as List? ?? const []).whereType<Map>().map(
        (reply) => Map<String, dynamic>.from(reply),
      ),
    );
    replies.add({
      'id': DateTime.now().millisecondsSinceEpoch.toString(),
      'author': profile.data()?['name'] ?? user.displayName ?? 'User',
      'userUid': user.uid,
      'photo': profile.data()?['photoURL'] ?? user.photoURL,
      'text': text,
      'date': DateTime.now().toIso8601String(),
      'likes': [],
    });
    setState(() {
      comment['replies'] = replies;
      _expandedReplies.add(commentId);
    });
    input?.clear();
    await _saveComments();
  }

  Future<void> _editComment(Map<String, dynamic> comment) async {
    final controller = TextEditingController(text: '${comment['text'] ?? ''}');
    final text = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Edit comment'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (text == null || text.isEmpty) return;
    setState(() {
      comment['text'] = text;
      comment['isEdited'] = true;
    });
    await _saveComments();
  }

  Future<void> _deleteComment(Map<String, dynamic> comment) async {
    setState(
      () => _comments.removeWhere((item) => item['id'] == comment['id']),
    );
    await _saveComments();
  }

  @override
  void dispose() {
    _input.dispose();
    for (final controller in _replyInputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLoggedIn = FirebaseAuth.instance.currentUser != null;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xff101010),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const Text(
                    'Comments',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '(${_comments.length})',
                    style: TextStyle(color: Colors.grey[500]),
                  ),
                  const Spacer(),
                  Icon(
                    _expanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    color: Colors.grey[400],
                  ),
                ],
              ),
            ),
          ),
          if (isLoggedIn) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _input,
                    onSubmitted: (_) => _addComment(),
                    decoration: const InputDecoration(
                      hintText: 'Add a comment...',
                      filled: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.all(Radius.circular(20)),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  onPressed: _addComment,
                  icon: const Icon(
                    Icons.send_rounded,
                    color: Color(0xff6366f1),
                  ),
                ),
              ],
            ),
          ] else ...[
            const SizedBox(height: 8),
            const Text(
              'Login to comment on this video',
              style: TextStyle(color: Colors.white54),
            ),
          ],
          if (_expanded) ...[
            const SizedBox(height: 10),
            if (_comments.isEmpty)
              const Text(
                'No comments yet. Be the first one to comment.',
                style: TextStyle(color: Colors.white54),
              )
            else
              ..._comments.map((comment) {
                final commentId = '${comment['id'] ?? ''}';
                final commentUid = comment['userUid'] is String
                    ? comment['userUid'] as String
                    : null;
                final currentUserId = FirebaseAuth.instance.currentUser?.uid;
                final likes = List<String>.from(
                  comment['likes'] ?? const <String>[],
                );
                final replies = (comment['replies'] as List? ?? const [])
                    .whereType<Map>()
                    .map((reply) => Map<String, dynamic>.from(reply))
                    .toList();
                final isOwner = comment['userUid'] == currentUserId;
                final replyInput = _replyInputs.putIfAbsent(
                  commentId,
                  TextEditingController.new,
                );
                return Container(
                  margin: const EdgeInsets.only(top: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: .035),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkWell(
                            onTap: commentUid == null
                                ? null
                                : () => _openCreatorProfilePage(
                                    context,
                                    commentUid,
                                  ),
                            borderRadius: BorderRadius.circular(20),
                            child: CircleAvatar(
                              radius: 16,
                              child: Text(
                                '${comment['author'] ?? 'U'}'.characters.first
                                    .toUpperCase(),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: InkWell(
                                        onTap: commentUid == null
                                            ? null
                                            : () => _openCreatorProfilePage(
                                                context,
                                                commentUid,
                                              ),
                                        child: Text(
                                          '${comment['author'] ?? 'User'}',
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (comment['userUid'] ==
                                        widget.blog.authorUid)
                                      const Text(
                                        'Author',
                                        style: TextStyle(
                                          color: Color(0xfff59e0b),
                                          fontSize: 11,
                                        ),
                                      ),
                                    if (isOwner) ...[
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: 'Edit comment',
                                        onPressed: () => _editComment(comment),
                                        icon: const Icon(
                                          Icons.edit_outlined,
                                          size: 17,
                                        ),
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: 'Delete comment',
                                        onPressed: () =>
                                            _deleteComment(comment),
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          size: 17,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                Text(
                                  '${comment['text'] ?? ''}',
                                  style: TextStyle(color: Colors.grey[300]),
                                ),
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    TextButton.icon(
                                      onPressed: () =>
                                          _toggleCommentLike(comment),
                                      icon: Icon(
                                        likes.contains(currentUserId)
                                            ? Icons.favorite_rounded
                                            : Icons.favorite_border_rounded,
                                        size: 16,
                                        color: likes.contains(currentUserId)
                                            ? const Color(0xffff0050)
                                            : null,
                                      ),
                                      label: Text('${likes.length}'),
                                    ),
                                    TextButton.icon(
                                      onPressed: () => setState(() {
                                        if (!_expandedReplies.add(commentId)) {
                                          _expandedReplies.remove(commentId);
                                        }
                                      }),
                                      icon: const Icon(
                                        Icons.reply_rounded,
                                        size: 17,
                                      ),
                                      label: Text(
                                        'Reply${replies.isEmpty ? '' : ' ${replies.length}'}',
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      ...replies.map(
                        (reply) => Padding(
                          padding: const EdgeInsets.only(left: 34, top: 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Icon(
                                Icons.subdirectory_arrow_right,
                                size: 16,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '${reply['author'] ?? 'User'}: ${reply['text'] ?? ''}',
                                  style: TextStyle(color: Colors.grey[300]),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_expandedReplies.contains(commentId))
                        Padding(
                          padding: const EdgeInsets.only(left: 34, top: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: replyInput,
                                  decoration: const InputDecoration(
                                    hintText: 'Write a reply...',
                                    isDense: true,
                                  ),
                                  onSubmitted: (_) => _addReply(comment),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Send reply',
                                onPressed: () => _addReply(comment),
                                icon: const Icon(Icons.send_rounded),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                );
              }),
          ],
        ],
      ),
    );
  }
}

Future<void> _recordStoryView(String storyId) async {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null || storyId.isEmpty) return;
  final reference = FirebaseFirestore.instance
      .collection('stories')
      .doc(storyId);
  await FirebaseFirestore.instance.runTransaction((transaction) async {
    final snapshot = await transaction.get(reference);
    final data = snapshot.data();
    if (!snapshot.exists || data == null || data['authorUid'] == uid) return;
    transaction.update(reference, {
      'seenBy': FieldValue.arrayUnion([uid]),
      'viewers': FieldValue.arrayUnion([uid]),
      'viewedByUids': FieldValue.arrayUnion([uid]),
    });
  });
}

int _storyViewerCount(Map<String, dynamic> story) {
  final uids = <String>{};
  final viewers = story['viewers'];
  if (viewers is List) {
    for (final entry in viewers) {
      final uid = entry is String
          ? entry
          : entry is Map
          ? '${entry['uid'] ?? ''}'
          : '';
      if (uid.isNotEmpty) uids.add(uid);
    }
  }
  for (final field in ['viewedByUids', 'seenBy']) {
    final values = story[field];
    if (values is List) uids.addAll(values.whereType<String>());
  }
  return uids.length;
}

ColorFilter? _storyImageFilter(String? filter) {
  const grayscale = <double>[
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
  ];
  const sepia = <double>[
    0.393,
    0.769,
    0.189,
    0,
    0,
    0.349,
    0.686,
    0.168,
    0,
    0,
    0.272,
    0.534,
    0.131,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
  ];
  switch (filter) {
    case 'grayscale(100%)':
      return const ColorFilter.matrix(grayscale);
    case 'sepia(100%)':
      return const ColorFilter.matrix(sepia);
    case 'invert(100%)':
      return const ColorFilter.matrix(<double>[
        -1,
        0,
        0,
        0,
        255,
        0,
        -1,
        0,
        0,
        255,
        0,
        0,
        -1,
        0,
        255,
        0,
        0,
        0,
        1,
        0,
      ]);
    case 'hue-rotate(90deg)':
      return const ColorFilter.matrix(<double>[
        0.213,
        -0.715,
        0.072,
        0,
        0,
        0.143,
        0.140,
        -0.283,
        0,
        0,
        -0.787,
        0.715,
        1.072,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
      ]);
    case 'contrast(150%) saturate(150%)':
      return const ColorFilter.matrix(<double>[
        2.0895,
        -0.53625,
        -0.054,
        0,
        -63.75,
        -0.15975,
        1.71375,
        -0.054,
        0,
        -63.75,
        -0.15975,
        -0.53625,
        2.196,
        0,
        -63.75,
        0,
        0,
        0,
        1,
        0,
      ]);
    default:
      return null;
  }
}

ImageProvider<Object>? _storyImageProvider(String? source) {
  if (source == null || source.isEmpty) return null;
  if (!source.startsWith('data:')) return NetworkImage(source);
  try {
    final data = UriData.fromUri(Uri.parse(source));
    return MemoryImage(data.contentAsBytes());
  } on FormatException {
    return null;
  }
}

Color? _storyOverlayColor(dynamic value) {
  if (value is num) return Color(value.toInt());
  if (value is! String) return null;
  final hex = RegExp(r'^#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').firstMatch(value);
  if (hex != null) {
    final digits = hex.group(1)!;
    final parsed = int.parse(digits, radix: 16);
    return Color(digits.length == 6 ? 0xff000000 | parsed : parsed);
  }
  final rgb = RegExp(
    r'^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([\d.]+))?\s*\)$',
  ).firstMatch(value);
  if (rgb == null) return null;
  final alpha = (double.tryParse(rgb.group(4) ?? '1')?.clamp(0.0, 1.0) ?? 1.0)
      .toDouble();
  return Color.fromRGBO(
    int.parse(rgb.group(1)!),
    int.parse(rgb.group(2)!),
    int.parse(rgb.group(3)!),
    alpha,
  );
}

List<Widget> _buildWebStoryTexts(
  dynamic rawTexts,
  BoxConstraints constraints, {
  required BuildContext context,
  dynamic rawMentionMap,
}) {
  if (rawTexts is String) {
    try {
      rawTexts = jsonDecode(rawTexts);
    } on FormatException {
      return const [];
    }
  }
  if (rawTexts is! List) return const [];
  final mentionMap = rawMentionMap is Map
      ? rawMentionMap.map(
          (key, value) => MapEntry('$key'.toLowerCase(), '$value'),
        )
      : <String, String>{};
  final textLayers =
      rawTexts.whereType<Map>().map((rawLayer) {
        final layer = Map<String, dynamic>.from(rawLayer);
        final x = (layer['x'] as num?)?.toDouble();
        final y = (layer['y'] as num?)?.toDouble();
        if (x != null && x >= 0 && x <= 1) layer['x'] = x * 100;
        if (y != null && y >= 0 && y <= 1) layer['y'] = y * 100;
        layer['size'] ??= layer['fontSize'];
        final style = '${layer['fontStyle'] ?? ''}';
        layer['font'] ??= style == 'Classic' ? 'serif' : 'sans-serif';
        if (layer['effect'] == 'Glow') {
          layer['bgColor'] ??= '#000000';
          layer['bgAlpha'] ??= 0.25;
        }
        return layer;
      }).toList()..sort((a, b) {
        final aZ = (a['zIndex'] as num?)?.toDouble() ?? 0;
        final bZ = (b['zIndex'] as num?)?.toDouble() ?? 0;
        return aZ.compareTo(bZ);
      });
  return textLayers.map((layer) {
    final x = ((layer['x'] as num?)?.toDouble() ?? 50)
        .clamp(0.0, 100.0)
        .toDouble();
    final y = ((layer['y'] as num?)?.toDouble() ?? 50)
        .clamp(0.0, 100.0)
        .toDouble();
    final foreground = _storyOverlayColor(layer['color']) ?? Colors.white;
    final background = _storyOverlayColor(layer['bgColor']);
    final backgroundAlpha =
        (((layer['bgAlpha'] as num?)?.toDouble() ?? 0).clamp(
          0.0,
          1.0,
        )).toDouble();
    final rotation =
        ((layer['rotation'] as num?)?.toDouble() ?? 0) * math.pi / 180;
    final font = '${layer['font'] ?? ''}';
    final fontFamily =
        const {'serif', 'sans-serif', 'monospace', 'cursive'}.contains(font)
        ? font
        : null;
    final size = (((layer['size'] as num?)?.toDouble() ?? 30).clamp(
      12.0,
      72.0,
    )).toDouble();
    final borderSize = ((layer['borderSize'] as num?)?.toDouble() ?? 0)
        .clamp(0.0, 8.0)
        .toDouble();
    final borderColor = _storyOverlayColor(layer['borderColor']);
    final opacity = ((layer['opacity'] as num?)?.toDouble() ?? 1)
        .clamp(0.0, 1.0)
        .toDouble();
    final letterSpacing = (layer['spacing'] as num?)?.toDouble() ?? 0;
    final animation = '${layer['animation'] ?? 'none'}';
    final outlineSize = ((layer['textOutlineSize'] as num?)?.toDouble() ?? 0)
        .clamp(0.0, 8.0)
        .toDouble();
    final text = '${layer['text'] ?? ''}';
    if (text.isEmpty) return const SizedBox.shrink();
    final style = TextStyle(
      color: foreground,
      fontSize: size,
      fontFamily: fontFamily,
      fontWeight: FontWeight.w700,
      letterSpacing: letterSpacing,
      shadows: [
        const Shadow(color: Colors.black54, blurRadius: 4),
        if (outlineSize > 0)
          Shadow(
            color:
                _storyOverlayColor(layer['textOutlineColor']) ?? Colors.black,
            blurRadius: outlineSize,
          ),
      ],
    );
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final match in RegExp(r'@([\w_]+)').allMatches(text)) {
      if (match.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, match.start)));
      }
      final uid = mentionMap[match.group(1)!.toLowerCase()];
      if (uid == null) {
        spans.add(TextSpan(text: match.group(0)));
      } else {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: InkWell(
              onTap: () => _openCreatorProfilePage(context, uid),
              child: Text(
                match.group(0)!,
                style: style.copyWith(color: const Color(0xff60a5fa)),
              ),
            ),
          ),
        );
      }
      cursor = match.end;
    }
    if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
    if (spans.isEmpty) spans.add(TextSpan(text: text));
    return Positioned(
      left: constraints.maxWidth * x / 100,
      top: constraints.maxHeight * y / 100,
      child: FractionalTranslation(
        translation: const Offset(-0.5, -0.5),
        child: Transform.rotate(
          angle: rotation,
          child: Container(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.88),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration:
                background != null && backgroundAlpha > 0 || borderSize > 0
                ? BoxDecoration(
                    color: background != null && backgroundAlpha > 0
                        ? background.withValues(alpha: backgroundAlpha)
                        : null,
                    borderRadius: BorderRadius.circular(4),
                    border: borderSize > 0 && borderColor != null
                        ? Border.all(color: borderColor, width: borderSize)
                        : null,
                  )
                : null,
            child: Opacity(
              opacity: opacity,
              child: _StoryTextMotion(
                animation: animation,
                child: Text.rich(
                  TextSpan(children: spans, style: style),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }).toList();
}

class _StoryViewerDialog extends StatefulWidget {
  const _StoryViewerDialog({
    required this.authorUid,
    required this.stories,
    required this.initialIndex,
    required this.onStoryShown,
  });

  final String authorUid;
  final List<Map<String, dynamic>> stories;
  final int initialIndex;
  final ValueChanged<String> onStoryShown;

  @override
  State<_StoryViewerDialog> createState() => _StoryViewerDialogState();
}

class _StoryViewerDialogState extends State<_StoryViewerDialog>
    with TickerProviderStateMixin {
  late final PageController _pageController;
  final TextEditingController _replyController = TextEditingController();
  late int _index;
  VideoPlayerController? _videoController;
  VideoPlayerController? _audioController;
  AnimationController? _progressController;
  Timer? _audioLimitTimer;
  DateTime? _audioLimitStartedAt;
  Duration _audioLimitRemaining = Duration.zero;
  bool _isPaused = false;
  bool _audioMuted = false;
  double _audioVolume = 1;
  static const Duration _storyDuration = Duration(seconds: 5);
  bool _videoAdvanceQueued = false;
  bool _isSendingReply = false;
  bool _isUpdatingLike = false;

  Map<String, dynamic> get _currentStory => widget.stories[_index];

  bool get _isOwner =>
      FirebaseAuth.instance.currentUser?.uid == _currentStory['authorUid'];

  List<String> get _currentLikes =>
      (_currentStory['likes'] as List? ?? const [])
          .whereType<String>()
          .toSet()
          .toList();

  bool get _currentUserLiked {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    return uid != null && _currentLikes.contains(uid);
  }

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex.clamp(0, widget.stories.length - 1);
    _pageController = PageController(initialPage: _index);
    _notifyStoryShown(_index);
    _attachVideoForIndex(_index);
    _attachAudioForIndex(_index);
    _startAutoAdvance();
  }

  void _notifyStoryShown(int index) {
    final storyId = '${widget.stories[index]['id'] ?? ''}';
    if (storyId.isNotEmpty) widget.onStoryShown(storyId);
  }

  Future<void> _attachVideoForIndex(int index) async {
    final story = widget.stories[index];
    final url = story['statusVideo'] as String?;
    _videoAdvanceQueued = false;
    final previous = _videoController;
    _videoController = null;
    await previous?.dispose();
    if (url == null || url.isEmpty) {
      if (mounted) setState(() {});
      return;
    }

    final controller = VideoPlayerController.networkUrl(Uri.parse(url));
    _videoController = controller;
    try {
      await controller.initialize();
      if (!mounted ||
          index != _index ||
          !identical(_videoController, controller)) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(false);
      await controller.setVolume(0);
      controller.addListener(_handleVideoProgress);
      if (!_isPaused) await controller.play();
    } catch (error) {
      if (identical(_videoController, controller)) {
        _videoController = null;
      }
      await controller.dispose();
      debugPrint('Could not initialize story video: $error');
      if (mounted && index == _index) _startAutoAdvance();
    }
    if (mounted) setState(() {});
  }

  Future<void> _attachAudioForIndex(int index) async {
    final previous = _audioController;
    _audioController = null;
    _audioLimitTimer?.cancel();
    _audioLimitTimer = null;
    _audioLimitStartedAt = null;
    _audioLimitRemaining = Duration.zero;
    await previous?.dispose();
    final story = widget.stories[index];
    final url = story['audioData'] as String?;
    if (url == null || url.isEmpty) return;
    final controller = VideoPlayerController.networkUrl(Uri.parse(url));
    _audioController = controller;
    try {
      await controller.initialize();
      if (!mounted ||
          index != _index ||
          !identical(_audioController, controller)) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(true);
      final settings = story['audioSettings'];
      final audioSettings =
          settings is List && settings.isNotEmpty && settings.first is Map
          ? settings.first as Map
          : null;
      _audioVolume = ((audioSettings?['volume'] as num?)?.toDouble() ?? 1)
          .clamp(0.0, 1.0)
          .toDouble();
      final durationMs = (audioSettings?['duration'] as num?)?.toInt() ?? 0;
      if (durationMs > 0) {
        _audioLimitRemaining = Duration(milliseconds: durationMs);
      }
      await controller.setVolume(_audioMuted ? 0 : _audioVolume);
      final mediaStart = (audioSettings?['mediaStart'] as num?)?.toDouble();
      if (mediaStart != null && mediaStart > 0) {
        await controller.seekTo(
          Duration(milliseconds: (mediaStart * 1000).round()),
        );
      }
      if (!_isPaused) {
        await controller.play();
        _startAudioLimitTimer();
      }
    } catch (error) {
      if (identical(_audioController, controller)) _audioController = null;
      await controller.dispose();
      debugPrint('Could not initialize story audio: $error');
      if (mounted && index == _index) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not play story audio')),
        );
      }
    }
  }

  void _startAutoAdvance() {
    final current = widget.stories[_index];
    final videoUrl = current['statusVideo'] as String?;
    if (videoUrl != null && videoUrl.isNotEmpty && _videoController != null) {
      _progressController?.stop();
      _progressController?.dispose();
      _progressController = null;
      return;
    }
    _progressController?.dispose();
    _progressController =
        AnimationController(vsync: this, duration: _storyDuration)
          ..addListener(() {
            if (mounted) setState(() {});
          })
          ..addStatusListener((status) {
            if (status == AnimationStatus.completed) _advanceCurrentStory();
          });
    if (_isPaused) {
      _progressController!.stop();
    } else {
      _progressController!.forward();
    }
    setState(() {});
  }

  void _handleVideoProgress() {
    final controller = _videoController;
    if (!mounted || controller == null || !controller.value.isInitialized)
      return;
    if (controller.value.isCompleted && !_isPaused && !_videoAdvanceQueued) {
      _videoAdvanceQueued = true;
      _advanceCurrentStory();
      return;
    }
    setState(() {});
  }

  void _startAudioLimitTimer() {
    if (_audioLimitRemaining == Duration.zero ||
        _audioLimitTimer != null ||
        _isPaused) {
      return;
    }
    _audioLimitStartedAt = DateTime.now();
    _audioLimitTimer = Timer(_audioLimitRemaining, () {
      _audioLimitTimer = null;
      _audioLimitStartedAt = null;
      _audioLimitRemaining = Duration.zero;
      _audioController?.pause();
    });
  }

  void _pauseAudioLimitTimer() {
    final startedAt = _audioLimitStartedAt;
    if (startedAt == null) return;
    _audioLimitRemaining -= DateTime.now().difference(startedAt);
    if (_audioLimitRemaining.isNegative) {
      _audioLimitRemaining = Duration.zero;
    }
    _audioLimitTimer?.cancel();
    _audioLimitTimer = null;
    _audioLimitStartedAt = null;
  }

  void _advanceCurrentStory() {
    if (!mounted) return;
    if (_index < widget.stories.length - 1) {
      _goToStory(_index + 1);
    } else {
      Navigator.pop(context);
    }
  }

  void _togglePause(bool value) {
    if (!mounted) return;
    setState(() => _isPaused = value);
    if (value) {
      _videoController?.pause();
      _audioController?.pause();
      _pauseAudioLimitTimer();
      _progressController?.stop();
    } else {
      if (_videoController != null && _videoController!.value.isInitialized) {
        _videoController!.play();
      }
      if (_audioController != null &&
          _audioController!.value.isInitialized &&
          !_audioMuted) {
        _audioController!.play();
        _startAudioLimitTimer();
      }
      _progressController?.forward();
    }
  }

  void _toggleAudioMute() {
    final controller = _audioController;
    if (controller == null || !controller.value.isInitialized) return;
    setState(() => _audioMuted = !_audioMuted);
    controller.setVolume(_audioMuted ? 0 : _audioVolume);
  }

  void _goToStory(int nextIndex) {
    if (nextIndex < 0 || nextIndex >= widget.stories.length) {
      Navigator.pop(context);
      return;
    }
    _pageController.animateToPage(
      nextIndex,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeInOut,
    );
  }

  void _onPageChanged(int index) {
    if (index == _index) return;
    setState(() => _index = index);
    _notifyStoryShown(index);
    _attachVideoForIndex(index);
    _attachAudioForIndex(index);
    _startAutoAdvance();
  }

  Future<void> _toggleLike() async {
    final user = FirebaseAuth.instance.currentUser;
    final storyId = '${_currentStory['id'] ?? ''}';
    if (user == null || storyId.isEmpty || _isUpdatingLike) return;
    setState(() => _isUpdatingLike = true);
    final reference = FirebaseFirestore.instance
        .collection('stories')
        .doc(storyId);
    try {
      final liked = await FirebaseFirestore.instance.runTransaction((
        transaction,
      ) async {
        final snapshot = await transaction.get(reference);
        if (!snapshot.exists) throw StateError('Story no longer exists');
        final likes = (snapshot.data()?['likes'] as List? ?? const [])
            .whereType<String>()
            .toSet();
        final wasLiked = likes.contains(user.uid);
        transaction.update(reference, {
          'likes': wasLiked
              ? FieldValue.arrayRemove([user.uid])
              : FieldValue.arrayUnion([user.uid]),
        });
        return !wasLiked;
      });
      if (mounted && '${_currentStory['id'] ?? ''}' == storyId) {
        final likes = _currentLikes.toSet();
        if (liked) {
          likes.add(user.uid);
        } else {
          likes.remove(user.uid);
        }
        setState(() => _currentStory['likes'] = likes.toList());
      }
    } catch (error) {
      debugPrint('Could not update story like: $error');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not update story like')),
        );
      }
    } finally {
      if (mounted) setState(() => _isUpdatingLike = false);
    }
  }

  Future<void> _showStoryUsers({required bool viewers}) async {
    final storyId = '${_currentStory['id'] ?? ''}';
    if (storyId.isEmpty) return;
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('stories')
          .doc(storyId)
          .get();
      if (!snapshot.exists) throw StateError('Story no longer exists');
      final data = snapshot.data() ?? const <String, dynamic>{};
      final ids = <String>{};
      if (viewers) {
        final rawViewers = data['viewers'];
        if (rawViewers is List) {
          for (final entry in rawViewers) {
            final id = entry is String
                ? entry
                : entry is Map
                ? '${entry['uid'] ?? ''}'
                : '';
            if (id.isNotEmpty) ids.add(id);
          }
        }
        for (final key in ['viewedByUids', 'seenBy']) {
          final values = data[key];
          if (values is List) ids.addAll(values.whereType<String>());
        }
      } else {
        final values = data['likes'];
        if (values is List) ids.addAll(values.whereType<String>());
      }

      final profiles = <String, Map<String, dynamic>>{};
      final userIds = ids.toList();
      for (var start = 0; start < userIds.length; start += 30) {
        final batch = userIds.skip(start).take(30).toList();
        final users = await FirebaseFirestore.instance
            .collection('users')
            .where(FieldPath.documentId, whereIn: batch)
            .get();
        for (final profile in users.docs) {
          profiles[profile.id] = profile.data();
        }
      }
      if (!mounted) return;
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: const Color(0xff171717),
        builder: (sheetContext) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * 0.6,
            child: Column(
              children: [
                ListTile(
                  title: Text(
                    viewers
                        ? 'Viewers (${ids.length})'
                        : 'Likes (${ids.length})',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  trailing: IconButton(
                    onPressed: () => Navigator.pop(sheetContext),
                    icon: const Icon(Icons.close),
                  ),
                ),
                Expanded(
                  child: ids.isEmpty
                      ? Center(
                          child: Text(
                            viewers
                                ? 'No one has viewed this story yet.'
                                : 'No one has liked this story yet.',
                            style: const TextStyle(color: Colors.white70),
                          ),
                        )
                      : ListView(
                          children: userIds.map((uid) {
                            final profile = profiles[uid] ?? const {};
                            final photo = _creatorAvatarProvider(
                              profile['photoURL'] as String?,
                            );
                            return ListTile(
                              leading: CircleAvatar(
                                backgroundImage: photo,
                                child: photo == null
                                    ? const Icon(Icons.person_outline)
                                    : null,
                              ),
                              title: Text('${profile['name'] ?? 'User'}'),
                              subtitle: Text(
                                profile['username'] == null
                                    ? ''
                                    : '@${profile['username']}',
                              ),
                              onTap: () {
                                Navigator.pop(sheetContext);
                                unawaited(
                                  _openCreatorProfilePage(context, uid),
                                );
                              },
                            );
                          }).toList(),
                        ),
                ),
              ],
            ),
          ),
        ),
      );
    } catch (error) {
      debugPrint(
        'Could not load story ${viewers ? 'viewers' : 'likes'}: $error',
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Could not load story ${viewers ? 'viewers' : 'likes'}',
            ),
          ),
        );
      }
    }
  }

  Future<void> _sendStoryReply() async {
    final user = FirebaseAuth.instance.currentUser;
    final recipientUid = '${_currentStory['authorUid'] ?? ''}';
    final storyId = '${_currentStory['id'] ?? ''}';
    final text = _replyController.text.trim();
    if (user == null ||
        recipientUid.isEmpty ||
        recipientUid == user.uid ||
        storyId.isEmpty ||
        text.isEmpty ||
        _isSendingReply) {
      return;
    }
    setState(() => _isSendingReply = true);
    final conversationId = user.uid.compareTo(recipientUid) < 0
        ? '${user.uid}_$recipientUid'
        : '${recipientUid}_${user.uid}';
    final conversation = FirebaseFirestore.instance
        .collection('conversations')
        .doc(conversationId);
    try {
      final profiles = await Future.wait([
        FirebaseFirestore.instance.collection('users').doc(user.uid).get(),
        FirebaseFirestore.instance.collection('users').doc(recipientUid).get(),
      ]);
      final senderProfile = profiles[0].data() ?? const <String, dynamic>{};
      final recipientProfile = profiles[1].data() ?? const <String, dynamic>{};
      final messageRef = conversation.collection('messages').doc();
      final batch = FirebaseFirestore.instance.batch();
      batch.set(messageRef, {
        'type': 'story_reply',
        'content': text,
        'text': text,
        'storyImage': _currentStory['statusImage'],
        'storyMessage':
            _currentStory['statusMessage'] ??
            _currentStory['storyText'] ??
            _currentStory['text'],
        'storyId': storyId,
        'senderUid': user.uid,
        'timestamp': FieldValue.serverTimestamp(),
      });
      batch.set(conversation, {
        'participants': [user.uid, recipientUid],
        'participantDetails': {
          user.uid: {
            'name': senderProfile['name'] ?? user.displayName ?? 'User',
            'photoURL': senderProfile['photoURL'] ?? user.photoURL,
          },
          recipientUid: {
            'name': recipientProfile['name'] ?? 'User',
            'photoURL': recipientProfile['photoURL'],
          },
        },
        'lastMessage': {
          'text': text,
          'senderUid': user.uid,
          'timestamp': FieldValue.serverTimestamp(),
          'isRead': false,
        },
      }, SetOptions(merge: true));
      await batch.commit();
      _replyController.clear();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Story reply sent')));
      }
    } catch (error) {
      debugPrint('Could not send story reply: $error');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not send story reply')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSendingReply = false);
    }
  }

  Future<void> _remixCurrentStory() async {
    final user = FirebaseAuth.instance.currentUser;
    final storyId = '${_currentStory['id'] ?? ''}';
    final imageUrl = _currentStory['statusImage'] as String?;
    final mentionedUids = _currentStory['mentionedUids'];
    if (user == null ||
        storyId.isEmpty ||
        imageUrl == null ||
        imageUrl.isEmpty ||
        mentionedUids is! List ||
        !mentionedUids.contains(user.uid) ||
        _isSendingReply) {
      return;
    }
    setState(() => _isSendingReply = true);
    try {
      final imageBytes = imageUrl.startsWith('data:')
          ? UriData.fromUri(Uri.parse(imageUrl)).contentAsBytes()
          : await FirebaseStorage.instance
                .refFromURL(imageUrl)
                .getData(20 * 1024 * 1024);
      if (imageBytes == null || imageBytes.isEmpty) {
        throw StateError('Story image could not be copied');
      }
      final profile = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();
      final profileData = profile.data() ?? const <String, dynamic>{};
      final authorName = '${_currentStory['authorName'] ?? 'Creator'}';
      final storageRef = FirebaseStorage.instance.ref(
        'stories/${user.uid}_${DateTime.now().millisecondsSinceEpoch}_remix.jpg',
      );
      await storageRef.putData(
        imageBytes,
        SettableMetadata(contentType: 'image/jpeg'),
      );
      final copiedImageUrl = await storageRef.getDownloadURL();
      await FirebaseFirestore.instance.collection('stories').add({
        'authorUid': user.uid,
        'authorName': profileData['name'] ?? user.displayName ?? 'User',
        'authorPhoto': profileData['photoURL'] ?? user.photoURL,
        'status': 'active',
        'mediaType': 'image',
        'statusImage': copiedImageUrl,
        'statusVideo': null,
        'statusMessage': null,
        'storyText': null,
        'storyGradient': '#6d28d9',
        'timestamp': FieldValue.serverTimestamp(),
        'expiresAt': DateTime.now()
            .add(const Duration(hours: 24))
            .toUtc()
            .toIso8601String(),
        'texts': [
          {
            'text': 'Via $authorName',
            'x': 50,
            'y': 12,
            'color': '#ffffff',
            'size': 24,
            'font': 'sans-serif',
            'bgColor': '#000000',
            'bgAlpha': 0.35,
            'zIndex': 20,
          },
        ],
        'sourceStoryId': storyId,
        'likes': const <String>[],
        'viewers': const <Map<String, dynamic>>[],
        'viewedByUids': const <String>[],
        'seenBy': const <String>[],
      });
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.pop(context);
      messenger?.showSnackBar(
        const SnackBar(content: Text('Added to your story')),
      );
    } catch (error) {
      debugPrint('Could not remix story: $error');
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Could not add story')));
      }
    } finally {
      if (mounted) setState(() => _isSendingReply = false);
    }
  }

  Future<void> _deleteStory() async {
    final user = FirebaseAuth.instance.currentUser;
    final storyId = '${_currentStory['id'] ?? ''}';
    if (user == null || !_isOwner || storyId.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete story?'),
        content: const Text('This story will be permanently removed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final story = Map<String, dynamic>.from(_currentStory);
      await FirebaseFirestore.instance
          .collection('stories')
          .doc(storyId)
          .delete();
      var cleanupFailed = false;
      for (final key in [
        'statusImage',
        'statusVideo',
        'storyDrawing',
        'audioData',
      ]) {
        final source = story[key];
        if (source is! String || source.isEmpty || source.startsWith('data:')) {
          continue;
        }
        try {
          await FirebaseStorage.instance.refFromURL(source).delete();
        } catch (error) {
          cleanupFailed = true;
          debugPrint('Could not remove deleted story media: $error');
        }
      }
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.pop(context);
      if (cleanupFailed && messenger != null) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Story deleted; some media could not be removed'),
          ),
        );
      }
    } catch (error) {
      debugPrint('Could not delete story: $error');
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Could not delete story')));
      }
    }
  }

  @override
  void dispose() {
    _progressController?.dispose();
    _audioLimitTimer?.cancel();
    _pageController.dispose();
    _replyController.dispose();
    _videoController?.removeListener(_handleVideoProgress);
    _videoController?.dispose();
    _audioController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final story = widget.stories[_index];
    final activeVideo = _videoController;
    final videoValue = activeVideo?.value;
    final progress =
        videoValue != null &&
            videoValue.isInitialized &&
            videoValue.duration.inMilliseconds > 0
        ? (videoValue.position.inMilliseconds /
                  videoValue.duration.inMilliseconds)
              .clamp(0.0, 1.0)
        : (_progressController?.value ?? 0.0);
    final authorName = '${story['authorName'] ?? 'Creator'}';
    final authorPhoto = _creatorAvatarProvider(story['authorPhoto'] as String?);
    final imageUrl = story['statusImage'] as String?;
    final videoUrl = story['statusVideo'] as String?;
    final textStory =
        (story['statusMessage'] ?? story['storyText'] ?? story['text'] ?? '')
            .toString()
            .trim();
    final textColorValue = story['storyTextColor'] as int? ?? 0xffffffff;
    final textColor = Color(textColorValue);
    final textSize = (story['storyTextSize'] as num?)?.toDouble() ?? 26;
    final rawStoryTextLayers = story['texts'] ?? story['storyTextData'];
    final hasTextLayers =
        rawStoryTextLayers is List && rawStoryTextLayers.isNotEmpty ||
        rawStoryTextLayers is String && rawStoryTextLayers.isNotEmpty;
    final hasMedia =
        (imageUrl != null && imageUrl.isNotEmpty) ||
        (videoUrl != null && videoUrl.isNotEmpty);
    final currentUid = FirebaseAuth.instance.currentUser?.uid;
    final storyMentions = story['mentionedUids'];
    final canRemix =
        currentUid != null &&
        storyMentions is List &&
        storyMentions.contains(currentUid) &&
        imageUrl != null &&
        imageUrl.isNotEmpty &&
        !_isOwner;

    return Dialog(
      insetPadding: EdgeInsets.zero,
      backgroundColor: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (_) => _togglePause(true),
        onLongPressEnd: (_) => _togglePause(false),
        onLongPressCancel: () => _togglePause(false),
        onTapUp: (details) {
          final height = MediaQuery.sizeOf(context).height;
          if (details.localPosition.dy < 110 ||
              details.localPosition.dy > height - 170) {
            return;
          }
          final width = MediaQuery.sizeOf(context).width;
          final localX = details.localPosition.dx;
          if (localX < width * 0.45) {
            if (_index > 0) {
              _goToStory(_index - 1);
            }
          } else {
            if (_index < widget.stories.length - 1) {
              _goToStory(_index + 1);
            } else {
              Navigator.pop(context);
            }
          }
        },
        child: SizedBox.expand(
          child: Stack(
            children: [
              PageView.builder(
                controller: _pageController,
                itemCount: widget.stories.length,
                onPageChanged: _onPageChanged,
                itemBuilder: (context, index) {
                  final item = widget.stories[index];
                  final itemImageUrl = item['statusImage'] as String?;
                  final itemVideoUrl = item['statusVideo'] as String?;
                  final itemText =
                      (item['statusMessage'] ??
                              item['storyText'] ??
                              item['text'] ??
                              '')
                          .toString()
                          .trim();
                  final itemTextColorValue =
                      item['storyTextColor'] as int? ?? 0xffffffff;
                  final itemTextColor = Color(itemTextColorValue);
                  final itemTextSize =
                      (item['storyTextSize'] as num?)?.toDouble() ?? 26;
                  final itemHasMedia =
                      (itemImageUrl != null && itemImageUrl.isNotEmpty) ||
                      (itemVideoUrl != null && itemVideoUrl.isNotEmpty);

                  final backgroundColor = Color(
                    (item['storyBackgroundColor'] as int?) ??
                        const Color(0xff1f2937).value,
                  );
                  final itemImageProvider = _storyImageProvider(itemImageUrl);
                  final drawingProvider = _storyImageProvider(
                    item['storyDrawing'] as String?,
                  );

                  return Container(
                    color: Colors.black,
                    child: LayoutBuilder(
                      builder: (context, constraints) => Stack(
                        fit: StackFit.expand,
                        children: [
                          Center(
                            child: itemHasMedia
                                ? (itemImageUrl != null &&
                                          itemImageUrl.isNotEmpty
                                      ? (itemImageProvider == null
                                            ? const Icon(
                                                Icons.broken_image_outlined,
                                                size: 50,
                                                color: Colors.white70,
                                              )
                                            : ColorFiltered(
                                                colorFilter:
                                                    _storyImageFilter(
                                                      item['imageFilter']
                                                          as String?,
                                                    ) ??
                                                    const ColorFilter.mode(
                                                      Colors.transparent,
                                                      BlendMode.dst,
                                                    ),
                                                child: Image(
                                                  image: itemImageProvider,
                                                  fit: BoxFit.contain,
                                                  width: double.infinity,
                                                  height: double.infinity,
                                                  errorBuilder: (_, __, ___) =>
                                                      const Icon(
                                                        Icons
                                                            .broken_image_outlined,
                                                        size: 50,
                                                        color: Colors.white70,
                                                      ),
                                                ),
                                              ))
                                      : (itemVideoUrl != null &&
                                                itemVideoUrl.isNotEmpty
                                            ? (_videoController != null &&
                                                      _videoController!
                                                          .value
                                                          .isInitialized
                                                  ? AspectRatio(
                                                      aspectRatio:
                                                          _videoController!
                                                              .value
                                                              .aspectRatio,
                                                      child: ColorFiltered(
                                                        colorFilter:
                                                            _storyImageFilter(
                                                              item['imageFilter']
                                                                  as String?,
                                                            ) ??
                                                            const ColorFilter.mode(
                                                              Colors
                                                                  .transparent,
                                                              BlendMode.dst,
                                                            ),
                                                        child: VideoPlayer(
                                                          _videoController!,
                                                        ),
                                                      ),
                                                    )
                                                  : const Center(
                                                      child:
                                                          CircularProgressIndicator(
                                                            color: Color(
                                                              0xfff59e0b,
                                                            ),
                                                          ),
                                                    ))
                                            : const Icon(
                                                Icons
                                                    .image_not_supported_outlined,
                                                size: 42,
                                                color: Colors.white70,
                                              )))
                                : Container(
                                    width: double.infinity,
                                    height: double.infinity,
                                    padding: const EdgeInsets.all(28),
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: backgroundColor,
                                    ),
                                    child: Text(
                                      itemText.isEmpty ? 'Story' : itemText,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: itemTextColor,
                                        fontSize: itemTextSize,
                                        fontWeight: FontWeight.w700,
                                        height: 1.2,
                                      ),
                                    ),
                                  ),
                          ),
                          if (drawingProvider != null)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: Image(
                                  image: drawingProvider,
                                  fit: BoxFit.contain,
                                ),
                              ),
                            ),
                          ..._buildWebStoryTexts(
                            item['texts'] ?? item['storyTextData'],
                            constraints,
                            context: context,
                            rawMentionMap: item['mentionMap'],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.42),
                        Colors.transparent,
                        Colors.black.withValues(alpha: 0.55),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 18,
                left: 16,
                right: 16,
                child: SafeArea(
                  child: Column(
                    children: [
                      Row(
                        children: List.generate(widget.stories.length, (i) {
                          final value = i < _index
                              ? 1.0
                              : i == _index
                              ? progress
                              : 0.0;
                          return Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(
                                right: i == widget.stories.length - 1 ? 0 : 4,
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(2),
                                child: LinearProgressIndicator(
                                  value: value,
                                  minHeight: 3,
                                  backgroundColor: Colors.white.withValues(
                                    alpha: 0.35,
                                  ),
                                  valueColor:
                                      const AlwaysStoppedAnimation<Color>(
                                        Colors.white,
                                      ),
                                ),
                              ),
                            ),
                          );
                        }),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              onTap: () => _openCreatorProfilePage(
                                context,
                                widget.authorUid,
                              ),
                              borderRadius: BorderRadius.circular(24),
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 18,
                                    backgroundImage: authorPhoto,
                                    child: authorPhoto == null
                                        ? const Icon(
                                            Icons.person_outline,
                                            size: 18,
                                          )
                                        : null,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      authorName,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (story['audioData'] is String &&
                              (story['audioData'] as String).isNotEmpty)
                            IconButton(
                              tooltip: _audioMuted
                                  ? 'Unmute story audio'
                                  : 'Mute story audio',
                              onPressed: _toggleAudioMute,
                              icon: Icon(
                                _audioMuted
                                    ? Icons.volume_off
                                    : Icons.volume_up,
                                color: Colors.white,
                              ),
                            ),
                          _CreatorFollowButton(creatorUid: widget.authorUid),
                          IconButton(
                            onPressed: () => Navigator.pop(context),
                            icon: const Icon(Icons.close, color: Colors.white),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              if (hasMedia && textStory.isNotEmpty && !hasTextLayers)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 106,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      textStory,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: textColor,
                        fontSize: textSize * 0.45,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              Positioned(
                left: 14,
                right: 14,
                bottom: 10,
                child: SafeArea(
                  top: false,
                  child: _isOwner
                      ? Row(
                          children: [
                            Expanded(
                              child: TextButton.icon(
                                onPressed: () => _showStoryUsers(viewers: true),
                                icon: const Icon(
                                  Icons.visibility_outlined,
                                  color: Colors.white,
                                ),
                                label: Text(
                                  '${_storyViewerCount(_currentStory)} viewers',
                                  style: const TextStyle(color: Colors.white),
                                ),
                              ),
                            ),
                            Expanded(
                              child: TextButton.icon(
                                onPressed: () =>
                                    _showStoryUsers(viewers: false),
                                icon: const Icon(
                                  Icons.favorite_border,
                                  color: Colors.white,
                                ),
                                label: Text(
                                  '${_currentLikes.length} likes',
                                  style: const TextStyle(color: Colors.white),
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Delete story',
                              onPressed: _deleteStory,
                              icon: const Icon(
                                Icons.delete_outline,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        )
                      : FirebaseAuth.instance.currentUser == null
                      ? const Center(
                          child: Text(
                            'Log in to like or reply',
                            style: TextStyle(color: Colors.white70),
                          ),
                        )
                      : Row(
                          children: [
                            IconButton(
                              tooltip: _currentUserLiked
                                  ? 'Unlike story'
                                  : 'Like story',
                              onPressed: _isUpdatingLike ? null : _toggleLike,
                              icon: Icon(
                                _currentUserLiked
                                    ? Icons.favorite
                                    : Icons.favorite_border,
                                color: _currentUserLiked
                                    ? const Color(0xffff0050)
                                    : Colors.white,
                                size: 28,
                              ),
                            ),
                            Text(
                              '${_currentLikes.length}',
                              style: const TextStyle(color: Colors.white),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: TextField(
                                controller: _replyController,
                                onSubmitted: (_) => _sendStoryReply(),
                                style: const TextStyle(color: Colors.white),
                                decoration: InputDecoration(
                                  hintText: 'Reply privately...',
                                  hintStyle: const TextStyle(
                                    color: Colors.white70,
                                  ),
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 12,
                                  ),
                                  filled: true,
                                  fillColor: Colors.black54,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(24),
                                    borderSide: const BorderSide(
                                      color: Colors.white54,
                                    ),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(24),
                                    borderSide: const BorderSide(
                                      color: Colors.white54,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Send reply',
                              onPressed: _isSendingReply
                                  ? null
                                  : _sendStoryReply,
                              icon: const Icon(
                                Icons.send_rounded,
                                color: Colors.white,
                              ),
                            ),
                            if (canRemix)
                              IconButton(
                                tooltip: 'Add to your story',
                                onPressed: _isSendingReply
                                    ? null
                                    : _remixCurrentStory,
                                icon: const Icon(
                                  Icons.add_box_outlined,
                                  color: Colors.white,
                                ),
                              ),
                          ],
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StoryStroke {
  const _StoryStroke({required this.points, required this.color});

  final List<Offset> points;
  final Color color;
}

class _StoryDrawingPainter extends CustomPainter {
  const _StoryDrawingPainter(this.strokes);

  final List<_StoryStroke> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      if (stroke.points.isEmpty) continue;
      final paint = Paint()
        ..color = stroke.color
        ..strokeWidth = math.max(3.0, size.shortestSide * 0.012)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      final path = Path()
        ..moveTo(
          stroke.points.first.dx * size.width,
          stroke.points.first.dy * size.height,
        );
      for (final point in stroke.points.skip(1)) {
        path.lineTo(point.dx * size.width, point.dy * size.height);
      }
      if (stroke.points.length == 1) {
        canvas.drawCircle(
          Offset(
            stroke.points.first.dx * size.width,
            stroke.points.first.dy * size.height,
          ),
          paint.strokeWidth / 2,
          Paint()..color = stroke.color,
        );
      } else {
        canvas.drawPath(path, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _StoryDrawingPainter oldDelegate) => true;
}

class _StoryTextMotion extends StatefulWidget {
  const _StoryTextMotion({required this.animation, required this.child});

  final String animation;
  final Widget child;

  @override
  State<_StoryTextMotion> createState() => _StoryTextMotionState();
}

class _StoryTextMotionState extends State<_StoryTextMotion>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _configureAnimation();
  }

  @override
  void didUpdateWidget(covariant _StoryTextMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) _configureAnimation();
  }

  void _configureAnimation() {
    _controller?.dispose();
    _controller = null;
    if (!const {
      'bounce',
      'pulse',
      'zoom',
      'slide',
    }.contains(widget.animation)) {
      return;
    }
    final looping = widget.animation == 'bounce' || widget.animation == 'pulse';
    _controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: looping ? 1600 : 500),
    );
    if (looping) {
      _controller!.repeat();
    } else {
      _controller!.forward();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) return widget.child;
    return AnimatedBuilder(
      animation: controller,
      child: widget.child,
      builder: (context, child) {
        final value = controller.value;
        switch (widget.animation) {
          case 'bounce':
            return Transform.translate(
              offset: Offset(0, -8 * math.sin(value * math.pi * 2)),
              child: child,
            );
          case 'pulse':
            return Transform.scale(
              scale: 1 + 0.06 * math.sin(value * math.pi * 2),
              child: child,
            );
          case 'zoom':
            return Transform.scale(scale: 0.35 + value * 0.65, child: child);
          case 'slide':
            return Transform.translate(
              offset: Offset(20 * (1 - value), 0),
              child: child,
            );
          default:
            return child ?? const SizedBox.shrink();
        }
      },
    );
  }
}

class ViyouVideoPlayer extends StatefulWidget {
  const ViyouVideoPlayer({super.key, required this.video});

  final BlogRecord video;

  @override
  State<ViyouVideoPlayer> createState() => _ViyouVideoPlayerState();
}

class _VideoFramePreview extends StatefulWidget {
  const _VideoFramePreview({required this.url});

  final String url;

  @override
  State<_VideoFramePreview> createState() => _VideoFramePreviewState();
}

class _VideoFramePreviewState extends State<_VideoFramePreview> {
  VideoPlayerController? _controller;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    VideoPlayerController? controller;
    try {
      controller = await _buildVideoController(widget.url);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      _controller = controller;
      setState(() {});
    } catch (_) {
      await controller?.dispose();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return _placeholder();
    }
    return AspectRatio(
      aspectRatio: controller.value.aspectRatio,
      child: VideoPlayer(controller),
    );
  }

  Widget _placeholder() => AspectRatio(
    aspectRatio: 16 / 9,
    child: Container(
      color: const Color(0xff202020),
      child: const Icon(Icons.movie_outlined, size: 42),
    ),
  );
}

class _FlickPage extends StatefulWidget {
  const _FlickPage({
    required this.blog,
    required this.isActive,
    this.onPinchChanged,
  });

  final BlogRecord blog;
  final bool isActive;
  final ValueChanged<bool>? onPinchChanged;

  @override
  State<_FlickPage> createState() => _FlickPageState();
}

class _FlickPageState extends State<_FlickPage> {
  static final Set<String> _viewedFlicksThisSession = <String>{};
  final FocusNode _playerFocusNode = FocusNode(debugLabel: 'Flicks');
  VideoPlayerController? _controller;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _blogSubscription;
  late final Future<void> _ready;
  int _likesCount = 0;
  int _commentsCount = 0;
  int _viewsCount = 0;
  bool _isLiked = false;
  bool _isFollowing = false;
  bool _isSaved = false;
  bool _showHeart = false;
  bool _controlsHidden = false;
  bool _edgeSpeedHeld = false;
  bool _keyboardSpeedHeld = false;
  bool _speedBoosted = false;
  bool _countedView = false;
  double _startSeconds = 0;
  double _endSeconds = 0;
  Timer? _heartTimer;

  @override
  void initState() {
    super.initState();
    _likesCount = widget.blog.likesCount;
    _commentsCount = widget.blog.commentsCount;
    _viewsCount = widget.blog.viewsCount;
    _isLiked = widget.blog.isLiked;
    _startSeconds = widget.blog.flickStartTime;
    _endSeconds = widget.blog.flickEndTime ?? widget.blog.duration;
    _playerFocusNode.addListener(_onPlayerFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.isActive) _playerFocusNode.requestFocus();
    });
    _blogSubscription = FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.blog.id)
        .snapshots()
        .listen(_syncFlickCounts);
    _ready = _initialize();
    _loadFollowState();
  }

  @override
  void didUpdateWidget(covariant _FlickPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive != widget.isActive) {
      if (widget.isActive) {
        setState(() {
          _controlsHidden = false;
          _showHeart = false;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.isActive) _playerFocusNode.requestFocus();
        });
      } else {
        _playerFocusNode.unfocus();
      }
      _setFlickActive(widget.isActive);
    }
  }

  Future<void> _initialize() async {
    final url = widget.blog.video;
    if (url == null || !hasPlayableMediaSource(url)) {
      throw const FormatException('This flick has no playable video URL');
    }
    final controller = await _buildVideoController(url);
    _controller = controller;
    await controller.initialize();
    final duration = controller.value.duration.inMilliseconds / 1000;
    if (_endSeconds <= 0 || _endSeconds > duration) _endSeconds = duration;
    await controller.setLooping(false);
    await controller.setVolume(_flicksGlobalMuted ? 0 : 1);
    if (_startSeconds > 0) {
      await controller.seekTo(
        Duration(milliseconds: (_startSeconds * 1000).round()),
      );
    }
    controller.addListener(_onFlickProgress);
    if (widget.isActive) {
      await _setFlickActive(true);
      await _syncFlickPlaybackSpeed();
    }
  }

  Future<void> _setFlickActive(bool isActive) async {
    final controller = _controller;
    if (!isActive) {
      _edgeSpeedHeld = false;
      _keyboardSpeedHeld = false;
      _controlsHidden = false;
      if (controller == null || !controller.value.isInitialized) return;
      await _syncFlickPlaybackSpeed();
      await controller.pause();
      return;
    }
    if (controller == null || !controller.value.isInitialized) return;
    unawaited(
      _recordSyncedWatchHistory(widget.blog.id, category: widget.blog.category),
    );
    await controller.play();
  }

  void _onPlayerFocusChanged() {
    if (_playerFocusNode.hasFocus || !_keyboardSpeedHeld) return;
    _keyboardSpeedHeld = false;
    unawaited(_syncFlickPlaybackSpeed());
  }

  KeyEventResult _handlePlayerKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.isActive) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.keyH && event is KeyDownEvent) {
      setState(() => _controlsHidden = !_controlsHidden);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyS) {
      if (event is KeyDownEvent && !_keyboardSpeedHeld) {
        _keyboardSpeedHeld = true;
        unawaited(_syncFlickPlaybackSpeed());
        return KeyEventResult.handled;
      }
      if (event is KeyUpEvent && _keyboardSpeedHeld) {
        _keyboardSpeedHeld = false;
        unawaited(_syncFlickPlaybackSpeed());
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Future<void> _syncFlickPlaybackSpeed() async {
    final shouldBoost = _edgeSpeedHeld || _keyboardSpeedHeld;
    if (shouldBoost == _speedBoosted) return;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      await controller.setPlaybackSpeed(shouldBoost ? 2 : 1);
      if (!mounted || !identical(controller, _controller)) return;
      setState(() => _speedBoosted = shouldBoost);
      if ((_edgeSpeedHeld || _keyboardSpeedHeld) != shouldBoost) {
        unawaited(_syncFlickPlaybackSpeed());
      }
    } catch (error) {
      if (mounted) _showMessage('Could not change playback speed: $error');
    }
  }

  void _onEdgeSpeedChanged(bool isActive) {
    _edgeSpeedHeld = isActive;
    unawaited(_syncFlickPlaybackSpeed());
  }

  void _handleFlickTap() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (controller.value.isPlaying) {
      unawaited(controller.pause());
    } else {
      unawaited(controller.play());
    }
  }

  void _handleFlickDoubleTap() {
    if (!_isLiked) unawaited(_toggleFlickLike());
    _heartTimer?.cancel();
    setState(() => _showHeart = true);
    _heartTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _showHeart = false);
    });
  }

  void _handlePinchOut() {
    if (!widget.isActive) return;
    setState(() => _controlsHidden = !_controlsHidden);
  }

  void _onFlickProgress() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final position = controller.value.position.inMilliseconds / 1000;
    if (_endSeconds > _startSeconds && position >= _endSeconds) {
      unawaited(
        controller.seekTo(
          Duration(milliseconds: (_startSeconds * 1000).round()),
        ),
      );
      unawaited(controller.play());
      return;
    }
    if (position < 5 || _countedView) return;
    _countedView = true;
    if (_viewedFlicksThisSession.add(widget.blog.id)) {
      unawaited(() async {
        try {
          final firestore = FirebaseFirestore.instance;
          await firestore.collection('blogs').doc(widget.blog.id).update({
            'views': FieldValue.increment(1),
          });
          final creatorUid = widget.blog.authorUid;
          if (creatorUid != null && creatorUid.isNotEmpty) {
            await firestore.collection('creatorViewEvents').add({
              'creatorUid': creatorUid,
              'contentId': widget.blog.id,
              'contentType': 'flick',
              'viewedAt': FieldValue.serverTimestamp(),
            });
          }
        } on FirebaseException catch (error) {
          debugPrint('Could not record Flick view: ${error.message}');
        }
      }());
    }
  }

  void _syncFlickCounts(DocumentSnapshot<Map<String, dynamic>> snapshot) {
    if (!mounted || !snapshot.exists) return;
    final data = snapshot.data() ?? {};
    final likes = data['likes'];
    final comments = data['comments'];
    final userId = FirebaseAuth.instance.currentUser?.uid;
    setState(() {
      _likesCount = likes is List
          ? likes.length
          : (likes is num ? likes.toInt() : 0);
      _commentsCount = comments is List ? comments.length : 0;
      _viewsCount = (data['views'] as num?)?.toInt() ?? 0;
      _isLiked = userId != null && likes is List && likes.contains(userId);
    });
  }

  Future<void> _loadFollowState() async {
    final user = FirebaseAuth.instance.currentUser;
    final authorUid = widget.blog.authorUid;
    if (user == null) return;
    final userDoc = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    if (!mounted) return;
    final data = userDoc.data() ?? {};
    final store = _CreatorFollowStore.instance;
    store.syncFromUserDocument(user.uid, data['following']);
    final savedBlogs = data['savedBlogs'];
    setState(() {
      _isFollowing =
          authorUid != null &&
          user.uid != authorUid &&
          store.isFollowing(authorUid);
      _isSaved = savedBlogs is List && savedBlogs.contains(widget.blog.id);
    });
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _requireLogin(String action) {
    _showMessage('Log in to $action');
  }

  Future<void> _toggleFlickLike() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _requireLogin('like Flicks');
      return;
    }
    final wasLiked = _isLiked;
    setState(() {
      _isLiked = !wasLiked;
      _likesCount = (_likesCount + (wasLiked ? -1 : 1)).clamp(0, 1 << 30);
    });
    final reference = FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.blog.id);
    try {
      await reference.update({
        'likes': wasLiked
            ? FieldValue.arrayRemove([user.uid])
            : FieldValue.arrayUnion([user.uid]),
      });
      if (!wasLiked &&
          widget.blog.authorUid != null &&
          widget.blog.authorUid != user.uid) {
        await FirebaseFirestore.instance.collection('notifications').add({
          'recipientUid': widget.blog.authorUid,
          'senderUid': user.uid,
          'senderName': user.displayName ?? 'User',
          'type': 'like',
          'blogId': widget.blog.id,
          'blogTitle': widget.blog.title,
          'date': DateTime.now().toIso8601String(),
          'read': false,
        });
      }
    } catch (error) {
      if (mounted)
        setState(() {
          _isLiked = wasLiked;
          _likesCount = (_likesCount + (wasLiked ? 1 : -1)).clamp(0, 1 << 30);
        });
      _showMessage('Could not update like: $error');
    }
  }

  Future<void> _toggleFollow() async {
    final user = FirebaseAuth.instance.currentUser;
    final authorUid = widget.blog.authorUid;
    if (user == null) {
      _requireLogin('follow creators');
      return;
    }
    if (authorUid == null || authorUid == user.uid) return;
    final store = _CreatorFollowStore.instance;
    await store.ensureLoaded();
    if (!mounted) return;
    final wasFollowing = store.isFollowing(authorUid);
    setState(() => _isFollowing = !wasFollowing);
    try {
      await store.toggle(authorUid);
    } catch (error) {
      if (mounted) setState(() => _isFollowing = wasFollowing);
      _showMessage('Could not update follow: $error');
    }
  }

  Future<void> _toggleMute() async {
    final controller = _controller;
    if (controller == null) return;
    final isMuted = controller.value.volume == 0;
    _flicksGlobalMuted = !isMuted;
    await controller.setVolume(isMuted ? 1 : 0);
    if (mounted) setState(() {});
  }

  Future<void> _toggleFlickSave() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _requireLogin('save Flicks');
      return;
    }
    final userRef = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid);
    await userRef.set({
      'savedBlogs': FieldValue.arrayUnion([widget.blog.id]),
    }, SetOptions(merge: true));
    if (mounted) setState(() => _isSaved = true);
    _showMessage('Flick saved to profile');
  }

  Future<void> _openFlickComments() async {
    final controller = _controller;
    await controller?.pause();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xff101010),
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * .78,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
            child: BlogComments(blog: widget.blog),
          ),
        ),
      ),
    );
    if (mounted && controller != null) await controller.play();
  }

  Future<void> _showFlickDescription() async {
    final controller = _controller;
    await controller?.pause();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '@${widget.blog.author} • ${_formatFlickDate(widget.blog.date)}',
                  style: TextStyle(color: Colors.grey[400]),
                ),
                const SizedBox(height: 14),
                Text(
                  widget.blog.title,
                  style: const TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (widget.blog.content.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(widget.blog.content),
                ],
                const SizedBox(height: 18),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(
                    Icons.music_note_rounded,
                    color: Color(0xfff59e0b),
                  ),
                  title: Text(_audioLabel),
                  subtitle: const Text('Viyou Audio'),
                  trailing: const Icon(Icons.open_in_new_rounded),
                  onTap: _openFlickAudio,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (mounted && controller != null) await controller.play();
  }

  String get _audioLabel =>
      widget.blog.isOriginalAudio || widget.blog.audioTitle == null
      ? '${widget.blog.title} - @${widget.blog.author}'
      : widget.blog.audioTitle!;

  String _formatFlickDate(DateTime date) {
    final age = DateTime.now().difference(date);
    if (age.inDays > 365) return '${age.inDays ~/ 365} years ago';
    if (age.inDays > 30) return '${age.inDays ~/ 30} months ago';
    if (age.inDays > 0) return '${age.inDays} days ago';
    if (age.inHours > 0) return '${age.inHours} hours ago';
    if (age.inMinutes > 0) return '${age.inMinutes} minutes ago';
    return 'Just now';
  }

  Future<void> _openFlickAudio() async {
    final source = widget.blog.audioUrl ?? widget.blog.video;
    final uri = source == null ? null : Uri.tryParse(source);
    if (uri == null || !await canLaunchUrl(uri)) {
      _showMessage('Audio is unavailable');
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _copyFlickLink() async {
    final link = _viyouContentUri('flick', widget.blog.id);
    await Clipboard.setData(ClipboardData(text: link.toString()));
    _showMessage('Flick link copied');
  }

  Future<void> _saveFlickToPlaylist() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _requireLogin('save Flicks to a playlist');
      return;
    }
    final snapshot = await FirebaseFirestore.instance
        .collection('playlists')
        .where('authorUid', isEqualTo: user.uid)
        .get();
    if (!mounted) return;
    if (snapshot.docs.isEmpty) {
      _showMessage('Create a playlist from your profile first');
      return;
    }
    final selectedId = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Save to playlist')),
            ...snapshot.docs.map(
              (playlist) => ListTile(
                leading: const Icon(Icons.playlist_play_rounded),
                title: Text('${playlist.data()['name'] ?? 'Playlist'}'),
                onTap: () => Navigator.pop(sheetContext, playlist.id),
              ),
            ),
          ],
        ),
      ),
    );
    if (selectedId == null) return;
    final ref = FirebaseFirestore.instance
        .collection('playlists')
        .doc(selectedId);
    final playlist = snapshot.docs
        .firstWhere((doc) => doc.id == selectedId)
        .data();
    final items = List<Map<String, dynamic>>.from(
      (playlist['items'] as List? ?? const []).whereType<Map>().map(
        (item) => Map<String, dynamic>.from(item),
      ),
    );
    if (items.any(
      (item) => (item['contentId'] ?? item['id']) == widget.blog.id,
    )) {
      _showMessage('Flick is already in this playlist');
      return;
    }
    items.add({
      'id': widget.blog.id,
      'contentId': widget.blog.id,
      'type': 'flick',
      'title': widget.blog.title,
      'image': widget.blog.primaryImage ?? '',
      'url': 'flicks.html?id=${widget.blog.id}',
      'addedAt': DateTime.now().toIso8601String(),
    });
    await ref.update({'items': items});
    _showMessage('Added to playlist');
  }

  Future<void> _reportFlick() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _requireLogin('report Flicks');
      return;
    }
    const reasons = [
      'Sexual content',
      'Violent or repulsive content',
      'Hateful or abusive content',
      'Harassment or bullying',
      'Spam or misleading',
      'Other',
    ];
    final selectedReason = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Report Flick')),
            ...reasons.map(
              (reason) => ListTile(
                title: Text(reason),
                onTap: () => Navigator.pop(sheetContext, reason),
              ),
            ),
          ],
        ),
      ),
    );
    if (selectedReason == null) return;
    String? reason = selectedReason;
    if (selectedReason == 'Other') {
      final reasonController = TextEditingController();
      reason = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Report Flick'),
          content: TextField(
            controller: reasonController,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(hintText: 'Describe the issue'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, reasonController.text.trim()),
              child: const Text('Submit'),
            ),
          ],
        ),
      );
      reasonController.dispose();
    }
    if (reason == null || reason.isEmpty) return;
    await FirebaseFirestore.instance.collection('reports').add({
      'blogId': widget.blog.id,
      'reporterUid': user.uid,
      'reason': reason,
      'date': DateTime.now().toIso8601String(),
    });
    _showMessage('Report submitted');
  }

  Future<void> _sendFlick() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _requireLogin('send Flicks');
      return;
    }
    final userSnapshot = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final following = List<String>.from(
      userSnapshot.data()?['following'] ?? const <String>[],
    );
    if (!mounted) return;
    if (following.isEmpty) {
      _showMessage('Follow someone to send them a Flick');
      return;
    }
    final selectedUid = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: FutureBuilder<List<DocumentSnapshot<Map<String, dynamic>>>>(
          future: Future.wait(
            following.map(
              (uid) =>
                  FirebaseFirestore.instance.collection('users').doc(uid).get(),
            ),
          ),
          builder: (context, snapshot) {
            final users = snapshot.data ?? const [];
            return ListView(
              shrinkWrap: true,
              children: [
                const ListTile(title: Text('Send Flick to')),
                if (snapshot.connectionState == ConnectionState.waiting)
                  const Center(child: CircularProgressIndicator()),
                ...users
                    .where((item) => item.exists)
                    .map(
                      (item) => ListTile(
                        leading: const CircleAvatar(
                          child: Icon(Icons.person_outline),
                        ),
                        title: Text('${item.data()?['name'] ?? 'User'}'),
                        subtitle: Text('@${item.data()?['username'] ?? ''}'),
                        onTap: () => Navigator.pop(sheetContext, item.id),
                      ),
                    ),
              ],
            );
          },
        ),
      ),
    );
    if (selectedUid != null) await _sendFlickToUser(selectedUid);
  }

  Future<void> _sendFlickToUser(String targetUid) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final conversationId = user.uid.compareTo(targetUid) < 0
        ? '${user.uid}_$targetUid'
        : '${targetUid}_${user.uid}';
    final conversationRef = FirebaseFirestore.instance
        .collection('conversations')
        .doc(conversationId);
    final messagesRef = conversationRef.collection('messages');
    final partnerSnapshot = await FirebaseFirestore.instance
        .collection('users')
        .doc(targetUid)
        .get();
    final senderSnapshot = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    final sender = senderSnapshot.data() ?? {};
    final partner = partnerSnapshot.data() ?? {};
    await messagesRef.add({
      'type': 'flick',
      'flickId': widget.blog.id,
      'videoUrl': widget.blog.video,
      'title': widget.blog.title,
      'senderUid': user.uid,
      'timestamp': FieldValue.serverTimestamp(),
    });
    await conversationRef.set({
      'participants': [user.uid, targetUid],
      'participantDetails': {
        user.uid: {
          'name': sender['name'] ?? user.displayName ?? 'User',
          'photoURL': sender['photoURL'] ?? user.photoURL,
        },
        targetUid: {
          'name': partner['name'] ?? 'User',
          'photoURL': partner['photoURL'],
        },
      },
      'lastMessage': {
        'text': 'Sent a Flick',
        'senderUid': user.uid,
        'timestamp': FieldValue.serverTimestamp(),
        'isRead': false,
      },
    }, SetOptions(merge: true));
    _showMessage('Flick sent');
  }

  Future<void> _openCreatorProfile() async {
    await _openCreatorProfilePage(context, widget.blog.authorUid);
  }

  Future<void> _showFlickMore() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xff151515),
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: Icon(
                _isSaved ? Icons.bookmark : Icons.bookmark_add_outlined,
              ),
              title: Text(_isSaved ? 'Saved to profile' : 'Save to profile'),
              onTap: () {
                Navigator.pop(sheetContext);
                _toggleFlickSave();
              },
            ),
            ListTile(
              leading: const Icon(Icons.playlist_add_rounded),
              title: const Text('Save to playlist'),
              onTap: () {
                Navigator.pop(sheetContext);
                _saveFlickToPlaylist();
              },
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('Copy link'),
              onTap: () {
                Navigator.pop(sheetContext);
                _copyFlickLink();
              },
            ),
            ListTile(
              leading: const Icon(Icons.flag_outlined),
              title: const Text('Report Flick'),
              onTap: () {
                Navigator.pop(sheetContext);
                _reportFlick();
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _heartTimer?.cancel();
    _playerFocusNode.removeListener(_onPlayerFocusChanged);
    _playerFocusNode.dispose();
    _blogSubscription?.cancel();
    _controller?.removeListener(_onFlickProgress);
    _controller?.dispose();
    super.dispose();
  }

  Widget _flickAction({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    Color color = Colors.white,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      IconButton(
        onPressed: onPressed,
        icon: Icon(icon, color: color, size: 29),
        tooltip: label,
        style: IconButton.styleFrom(
          backgroundColor: Colors.black.withValues(alpha: .42),
          fixedSize: const Size(48, 48),
        ),
      ),
      Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontSize: 11),
      ),
      const SizedBox(height: 12),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: _ready,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const ColoredBox(
            color: Colors.black,
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasError ||
            _controller == null ||
            !_controller!.value.isInitialized) {
          return ColoredBox(
            color: Colors.black,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'Flick video unavailable\n${snapshot.error ?? ''}',
                  textAlign: TextAlign.center,
                  maxLines: 5,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          );
        }
        final controller = _controller!;
        return Focus(
          focusNode: _playerFocusNode,
          onKeyEvent: _handlePlayerKeyEvent,
          child: _FlicksGestureSurface(
            onTap: _handleFlickTap,
            onDoubleTap: _handleFlickDoubleTap,
            onPinchOut: _handlePinchOut,
            onPointerCountChanged: widget.onPinchChanged,
            onEdgeSpeedChanged: _onEdgeSpeedChanged,
            child: ColoredBox(
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Center(
                    child: AspectRatio(
                      aspectRatio: controller.value.aspectRatio,
                      child: VideoPlayer(controller),
                    ),
                  ),
                  if (!_controlsHidden)
                    Positioned(
                      top: MediaQuery.paddingOf(context).top + 12,
                      right: 12,
                      child: IconButton.filledTonal(
                        onPressed: _toggleMute,
                        tooltip: controller.value.volume == 0
                            ? 'Unmute'
                            : 'Mute',
                        icon: Icon(
                          controller.value.volume == 0
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                        ),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black.withValues(alpha: .45),
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ),
                  if (!_controlsHidden)
                    Align(
                      alignment: Alignment.bottomLeft,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 82, 46),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            InkWell(
                              onTap: _openCreatorProfile,
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 20,
                                    child: Text(
                                      widget.blog.author.isEmpty
                                          ? 'V'
                                          : widget.blog.author[0].toUpperCase(),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Flexible(
                                    child: Text(
                                      '@${widget.blog.author}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w800,
                                        shadows: [
                                          Shadow(
                                            color: Colors.black87,
                                            blurRadius: 8,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (FirebaseAuth.instance.currentUser?.uid !=
                                      widget.blog.authorUid)
                                    TextButton(
                                      onPressed: _toggleFollow,
                                      child: Text(
                                        _isFollowing ? 'Following' : 'Follow',
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 10),
                            InkWell(
                              onTap: _showFlickDescription,
                              child: Text(
                                widget.blog.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                  shadows: [
                                    Shadow(
                                      color: Colors.black87,
                                      blurRadius: 8,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (widget.blog.isDramaEpisode &&
                                widget.blog.dramaPlaylistId != null &&
                                widget.blog.episodeNumber != null) ...[
                              const SizedBox(height: 8),
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  backgroundColor: Colors.white.withValues(
                                    alpha: .18,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                ),
                                onPressed: () => _openDramaPlaylistEpisode(
                                  context,
                                  widget.blog.dramaPlaylistId!,
                                  episodeNumber: widget.blog.episodeNumber,
                                ),
                                icon: const Icon(
                                  Icons.video_library_outlined,
                                  size: 16,
                                ),
                                label: Text(
                                  'Part ${widget.blog.episodeNumber} · ${widget.blog.dramaName ?? 'Flicks Drama'} — Watch Series',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                            const SizedBox(height: 4),
                            Text(
                              '${widget.blog.category} • ${_formatFlickDate(widget.blog.date)}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                shadows: [
                                  Shadow(color: Colors.black87, blurRadius: 8),
                                ],
                              ),
                            ),
                            if (widget.blog.content.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              InkWell(
                                onTap: _showFlickDescription,
                                child: Text(
                                  widget.blog.content,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white70),
                                ),
                              ),
                            ],
                            const SizedBox(height: 8),
                            InkWell(
                              onTap: _openFlickAudio,
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.music_note_rounded,
                                    size: 16,
                                    color: Color(0xfff59e0b),
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      _audioLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (!_controlsHidden)
                    Positioned(
                      top: MediaQuery.sizeOf(context).height * .2,
                      right: 6,
                      bottom: MediaQuery.sizeOf(context).height * .14,
                      width: 64,
                      child: SingleChildScrollView(
                        child: Column(
                          children: [
                            _flickAction(
                              icon: _isLiked
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              label: '$_likesCount',
                              color: _isLiked
                                  ? const Color(0xffff0050)
                                  : Colors.white,
                              onPressed: _toggleFlickLike,
                            ),
                            _flickAction(
                              icon: Icons.mode_comment_outlined,
                              label: '$_commentsCount',
                              onPressed: _openFlickComments,
                            ),
                            _flickAction(
                              icon: Icons.share_outlined,
                              label: 'Share',
                              onPressed: _copyFlickLink,
                            ),
                            _flickAction(
                              icon: Icons.playlist_add_rounded,
                              label: 'Playlist',
                              onPressed: _saveFlickToPlaylist,
                            ),
                            _flickAction(
                              icon: Icons.send_rounded,
                              label: 'Send',
                              onPressed: _sendFlick,
                            ),
                            _flickAction(
                              icon: Icons.flag_outlined,
                              label: 'Report',
                              onPressed: _reportFlick,
                            ),
                            _flickAction(
                              icon: _isSaved
                                  ? Icons.bookmark_rounded
                                  : Icons.bookmark_border_rounded,
                              label: 'Save',
                              onPressed: _toggleFlickSave,
                            ),
                            _flickAction(
                              icon: Icons.visibility_outlined,
                              label: '$_viewsCount',
                              onPressed: () {},
                            ),
                            _flickAction(
                              icon: Icons.more_horiz_rounded,
                              label: 'More',
                              onPressed: _showFlickMore,
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (!_controlsHidden)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 10,
                      child: VideoProgressIndicator(
                        controller,
                        allowScrubbing: true,
                        colors: const VideoProgressColors(
                          playedColor: Color(0xffff0050),
                          bufferedColor: Colors.white38,
                          backgroundColor: Colors.white24,
                        ),
                      ),
                    ),
                  if (_showHeart)
                    const Center(
                      child: Icon(
                        Icons.favorite_rounded,
                        color: Color(0xffff0050),
                        size: 94,
                      ),
                    ),
                  if (!controller.value.isPlaying && !_controlsHidden)
                    const Center(
                      child: Icon(
                        Icons.play_circle_fill_rounded,
                        size: 76,
                        color: Colors.white70,
                      ),
                    ),
                  if (_speedBoosted)
                    Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: .72),
                          borderRadius: BorderRadius.circular(24),
                        ),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                          child: Text(
                            '2×',
                            style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class ViyouChatPage extends StatefulWidget {
  const ViyouChatPage({
    super.key,
    required this.partnerUid,
    required this.partnerName,
    this.partnerPhoto,
  });

  final String partnerUid;
  final String partnerName;
  final String? partnerPhoto;

  @override
  State<ViyouChatPage> createState() => _ViyouChatPageState();
}

class _ViyouChatPageState extends State<ViyouChatPage> {
  final _input = TextEditingController();
  late final String _conversationId;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _conversationStream;
  Timer? _typingTimer;
  bool _typingStatusActive = false;
  bool _isPartnerBlocked = false;
  bool _blockedByPartner = false;
  bool _blockStatusLoaded = false;
  bool _blockStatusFailed = false;

  @override
  void initState() {
    super.initState();
    final uid = FirebaseAuth.instance.currentUser!.uid;
    _conversationId = uid.compareTo(widget.partnerUid) < 0
        ? '${uid}_${widget.partnerUid}'
        : '${widget.partnerUid}_$uid';
    _conversationStream = FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .snapshots();
    _markConversationRead();
    _loadBlockStatus();
  }

  Future<void> _markConversationRead() async {
    final conversation = FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId);
    if (!(await conversation.get()).exists) return;
    await conversation.set({
      'lastMessage': {'isRead': true},
    }, SetOptions(merge: true));
    final messages = await FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .collection('messages')
        .get();
    final unreadMessages = messages.docs.where((message) {
      final data = message.data();
      return data['senderUid'] == widget.partnerUid && data['isRead'] != true;
    }).toList();
    for (var start = 0; start < unreadMessages.length; start += 450) {
      final batch = FirebaseFirestore.instance.batch();
      for (final message in unreadMessages.skip(start).take(450)) {
        batch.update(message.reference, {'isRead': true});
      }
      await batch.commit();
    }
  }

  Future<void> _loadBlockStatus() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      final snapshots = await Future.wait([
        FirebaseFirestore.instance.collection('users').doc(user.uid).get(),
        FirebaseFirestore.instance
            .collection('users')
            .doc(widget.partnerUid)
            .get(),
      ]);
      if (!mounted) return;
      final blockedUsers = List<String>.from(
        snapshots[0].data()?['blockedUsers'] ?? const <dynamic>[],
      );
      final blockedBy = List<String>.from(
        snapshots[1].data()?['blockedBy'] ?? const <dynamic>[],
      );
      setState(() {
        _isPartnerBlocked = blockedUsers.contains(widget.partnerUid);
        _blockedByPartner = blockedBy.contains(user.uid);
        _blockStatusLoaded = true;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _blockStatusLoaded = true;
          _blockStatusFailed = true;
        });
      }
    }
  }

  Future<void> _togglePartnerBlock() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final operation = _isPartnerBlocked
        ? FieldValue.arrayRemove([widget.partnerUid])
        : FieldValue.arrayUnion([widget.partnerUid]);
    final reciprocal = _isPartnerBlocked
        ? FieldValue.arrayRemove([user.uid])
        : FieldValue.arrayUnion([user.uid]);
    try {
      await Future.wait([
        FirebaseFirestore.instance.collection('users').doc(user.uid).update({
          'blockedUsers': operation,
        }),
        FirebaseFirestore.instance
            .collection('users')
            .doc(widget.partnerUid)
            .update({'blockedBy': reciprocal}),
      ]);
      if (!mounted) return;
      setState(() => _isPartnerBlocked = !_isPartnerBlocked);
      _showChatNotice(_isPartnerBlocked ? 'User blocked' : 'User unblocked');
    } catch (error) {
      _showChatNotice('Could not update block setting: $error');
    }
  }

  void _handleTyping(String value) {
    _typingTimer?.cancel();
    final isTyping = value.trim().isNotEmpty;
    unawaited(_setTypingStatus(isTyping));
    if (isTyping) {
      _typingTimer = Timer(
        const Duration(milliseconds: 1600),
        () => _setTypingStatus(false),
      );
    }
  }

  Future<void> _setTypingStatus(bool isTyping) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || isTyping == _typingStatusActive) return;
    try {
      final conversation = FirebaseFirestore.instance
          .collection('conversations')
          .doc(_conversationId);
      if (isTyping && !(await conversation.get()).exists) return;
      await conversation.set({
        'typingStatus': {
          user.uid: isTyping ? FieldValue.serverTimestamp() : null,
        },
      }, SetOptions(merge: true));
      _typingStatusActive = isTyping;
    } catch (_) {}
  }

  @override
  void dispose() {
    _typingTimer?.cancel();
    unawaited(_setTypingStatus(false));
    _input.dispose();
    super.dispose();
  }

  Future<void> _sendMessage() async {
    final text = _input.text.trim();
    final user = FirebaseAuth.instance.currentUser;
    if (text.isEmpty ||
        user == null ||
        !_blockStatusLoaded ||
        _blockStatusFailed ||
        _isPartnerBlocked ||
        _blockedByPartner) {
      return;
    }
    _input.clear();
    _typingTimer?.cancel();
    unawaited(_setTypingStatus(false));
    final messages = FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .collection('messages');
    await messages.add({
      'type': 'text',
      'text': text,
      'content': text,
      'senderUid': user.uid,
      'timestamp': FieldValue.serverTimestamp(),
      'isRead': false,
    });
    await _updateConversationPreview(text, user);
  }

  Future<void> _updateConversationPreview(String text, User user) async {
    final profile = await FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid)
        .get();
    await FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .set({
          'participants': [user.uid, widget.partnerUid],
          'participantDetails': {
            user.uid: {
              'name': profile.data()?['name'] ?? user.displayName ?? 'User',
              'photoURL': profile.data()?['photoURL'] ?? user.photoURL,
            },
            widget.partnerUid: {
              'name': widget.partnerName,
              'photoURL': widget.partnerPhoto,
            },
          },
          'lastMessage': {
            'text': text,
            'senderUid': user.uid,
            'timestamp': FieldValue.serverTimestamp(),
            'isRead': false,
          },
        }, SetOptions(merge: true));
  }

  Future<void> _pickAttachment() async {
    if (!_blockStatusLoaded ||
        _blockStatusFailed ||
        _isPartnerBlocked ||
        _blockedByPartner) {
      return;
    }
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf', 'jpg', 'jpeg', 'png', 'webp'],
    );
    if (result.isEmpty) return;

    final file = result.single;
    final extension = file.extension?.toLowerCase() ?? '';
    final isPdf = extension == 'pdf';
    final sizeLimit = isPdf ? 5 * 1024 * 1024 : 10 * 1024 * 1024;
    final fileSize = await file.length();
    if (fileSize != null && fileSize > sizeLimit) {
      _showChatNotice(
        isPdf
            ? 'PDF files must be 5 MB or smaller'
            : 'Images must be 10 MB or smaller',
      );
      return;
    }

    final bytes = await file.readAsBytes();
    if (bytes.lengthInBytes > sizeLimit) {
      _showChatNotice(
        isPdf
            ? 'PDF files must be 5 MB or smaller'
            : 'Images must be 10 MB or smaller',
      );
      return;
    }
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      final safeName = file.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final mimeType = isPdf
          ? 'application/pdf'
          : 'image/${extension == 'jpg' ? 'jpeg' : extension}';
      final storageRef = FirebaseStorage.instance.ref().child(
        'chat_media/$_conversationId/${DateTime.now().millisecondsSinceEpoch}_$safeName',
      );
      final uploaded = await storageRef.putData(
        bytes,
        SettableMetadata(contentType: mimeType),
      );
      final url = await uploaded.ref.getDownloadURL();
      await FirebaseFirestore.instance
          .collection('conversations')
          .doc(_conversationId)
          .collection('messages')
          .add({
            'type': isPdf ? 'pdf' : 'image',
            'content': url,
            'text': isPdf ? '[PDF Document]' : '[Image]',
            'fileName': file.name,
            'senderUid': user.uid,
            'timestamp': FieldValue.serverTimestamp(),
            'isRead': false,
          });
      await _updateConversationPreview(
        isPdf ? '[PDF Document]' : '[Image]',
        user,
      );
    } catch (error) {
      _showChatNotice('File upload failed: $error');
    }
  }

  void _openPdf(String url, String fileName) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => _ChatPdfReaderPage(url: url, fileName: fileName),
      ),
    );
  }

  Future<void> _openSharedContent(Map<String, dynamic> data) async {
    final type = data['type'];
    if (type == 'flick') {
      final flickId = data['flickId'];
      if (flickId is! String || flickId.isEmpty) {
        _showChatNotice('This shared Flick is unavailable');
        return;
      }
      try {
        final snapshot = await FirebaseFirestore.instance
            .collection('blogs')
            .doc(flickId)
            .get();
        if (!mounted) return;
        if (!snapshot.exists) {
          _showChatNotice('This Flick is no longer available');
          return;
        }
        final flick = BlogRecord.fromMap(flickId, snapshot.data() ?? const {});
        await Navigator.push<void>(
          context,
          MaterialPageRoute<void>(
            builder: (_) => ViyouVideoPlayer(video: flick),
          ),
        );
      } catch (error) {
        _showChatNotice('Could not open Flick: $error');
      }
      return;
    }

    final content = '${data['content'] ?? ''}';
    Uri? uri;
    if (type == 'youtube') {
      uri = Uri.tryParse(content);
      if (uri == null || !uri.hasScheme) {
        uri = Uri.https('www.youtube.com', '/watch', {'v': content});
      }
    } else if (type == 'watch' && data['blogId'] is String) {
      uri = _viyouContentUri('watch', data['blogId'] as String);
    }
    if (uri != null) await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  void _openImage(String url) {
    Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => _ChatImageViewerPage(url: url)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser!;
    final partnerPhoto = _creatorAvatarProvider(widget.partnerPhoto);
    final stream = FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .collection('messages')
        .snapshots();
    return Scaffold(
      backgroundColor: const Color(0xff080808),
      appBar: AppBar(
        backgroundColor: const Color(0xff111111),
        title: InkWell(
          onTap: () => _openCreatorProfilePage(context, widget.partnerUid),
          borderRadius: BorderRadius.circular(24),
          child: Row(
            children: [
              CircleAvatar(
                radius: 17,
                backgroundImage: partnerPhoto,
                child: partnerPhoto == null
                    ? const Icon(Icons.person, size: 18)
                    : null,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.partnerName),
                    StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                      stream: _conversationStream,
                      builder: (context, snapshot) {
                        final typing = Map<String, dynamic>.from(
                          snapshot.data?.data()?['typingStatus'] ?? const {},
                        );
                        final typingAt = typing[widget.partnerUid];
                        final isTyping =
                            typingAt is Timestamp &&
                            DateTime.now()
                                    .difference(typingAt.toDate())
                                    .inSeconds <
                                6;
                        return Text(
                          _blockedByPartner
                              ? 'You cannot reply to this conversation'
                              : isTyping
                              ? 'Typing...'
                              : 'Message securely on Viyou',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isTyping
                                ? const Color(0xff10b981)
                                : Colors.grey[500],
                            fontSize: 11,
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          IconButton(
            onPressed: () =>
                _showChatNotice('Video calls are not available yet'),
            icon: const Icon(Icons.videocam_outlined),
            tooltip: 'Video call',
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (action) {
              if (action == 'copy') {
                Clipboard.setData(ClipboardData(text: widget.partnerUid));
                _showChatNotice('User ID copied');
              } else if (action == 'clear') {
                _clearChatForMe();
              } else if (action == 'block') {
                _togglePartnerBlock();
              } else if (action == 'profile') {
                unawaited(
                  launchUrl(
                    Uri.https('viyou.in', '/profile.html', {
                      'uid': widget.partnerUid,
                    }),
                    mode: LaunchMode.externalApplication,
                  ),
                );
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'profile',
                child: Text('View profile'),
              ),
              const PopupMenuItem(value: 'copy', child: Text('Copy user ID')),
              const PopupMenuItem(
                value: 'clear',
                child: Text('Clear chat for me'),
              ),
              PopupMenuItem(
                value: 'block',
                child: Text(_isPartnerBlocked ? 'Unblock user' : 'Block user'),
              ),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Icon(Icons.more_vert_rounded),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: stream,
              builder: (context, snapshot) {
                final messages =
                    (snapshot.data?.docs ?? []).where((message) {
                      final deletedBy = message.data()['deletedBy'];
                      return deletedBy is! List ||
                          !deletedBy.contains(user.uid);
                    }).toList()..sort((a, b) {
                      final aTime = _chatMessageDate(a.data()['timestamp']);
                      final bTime = _chatMessageDate(b.data()['timestamp']);
                      final byTime = aTime.compareTo(bTime);
                      return byTime == 0 ? a.id.compareTo(b.id) : byTime;
                    });
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                return ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.fromLTRB(12, 18, 12, 14),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final message = messages[messages.length - 1 - index];
                    final data = message.data();
                    final sent = data['senderUid'] == user.uid;
                    final type = '${data['type'] ?? 'text'}';
                    final timestamp = data['timestamp'];
                    final reactions = Map<String, dynamic>.from(
                      data['reactions'] ?? const {},
                    );
                    final messageDate = _chatMessageDate(timestamp);
                    final olderMessage = index < messages.length - 1
                        ? messages[messages.length - 2 - index]
                        : null;
                    final showDateHeader =
                        olderMessage == null ||
                        !_isSameChatDay(
                          messageDate,
                          _chatMessageDate(olderMessage.data()['timestamp']),
                        );
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (showDateHeader) _chatDateDivider(messageDate),
                        GestureDetector(
                          onLongPress: () =>
                              _showMessageActions(message, data, sent),
                          child: Align(
                            alignment: sent
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 6),
                              padding: const EdgeInsets.fromLTRB(12, 9, 10, 6),
                              constraints: const BoxConstraints(maxWidth: 330),
                              decoration: BoxDecoration(
                                color: sent
                                    ? const Color(0xff4c3bb8)
                                    : const Color(0xff1d1d1d),
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(18),
                                  topRight: const Radius.circular(18),
                                  bottomLeft: Radius.circular(sent ? 18 : 4),
                                  bottomRight: Radius.circular(sent ? 4 : 18),
                                ),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (type == 'pdf')
                                    InkWell(
                                      onTap: () => _openPdf(
                                        '${data['content'] ?? ''}',
                                        '${data['fileName'] ?? 'Document.pdf'}',
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.picture_as_pdf_rounded,
                                            color: Colors.redAccent,
                                          ),
                                          const SizedBox(width: 8),
                                          Flexible(
                                            child: Text(
                                              '${data['fileName'] ?? 'PDF document'}',
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          const Icon(
                                            Icons.open_in_new_rounded,
                                            size: 18,
                                          ),
                                        ],
                                      ),
                                    )
                                  else if (type == 'image' &&
                                      data['content'] is String)
                                    GestureDetector(
                                      onTap: () =>
                                          _openImage(data['content'] as String),
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(10),
                                        child: Image.network(
                                          data['content'] as String,
                                          width: 240,
                                          fit: BoxFit.cover,
                                          errorBuilder: (_, __, ___) =>
                                              const Icon(
                                                Icons.broken_image_outlined,
                                              ),
                                        ),
                                      ),
                                    )
                                  else if (type == 'youtube')
                                    TextButton.icon(
                                      onPressed: () => _openSharedContent(data),
                                      icon: const Icon(
                                        Icons.play_circle_outline,
                                      ),
                                      label: const Text('Open YouTube video'),
                                    )
                                  else if (type == 'watch')
                                    InkWell(
                                      onTap: () => _openSharedContent(data),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.play_circle_outline),
                                          const SizedBox(width: 8),
                                          Flexible(
                                            child: Text(
                                              '${data['title'] ?? 'Shared video'}',
                                            ),
                                          ),
                                        ],
                                      ),
                                    )
                                  else if (type == 'flick')
                                    InkWell(
                                      onTap: () => _openSharedContent(data),
                                      child: Container(
                                        padding: const EdgeInsets.all(10),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(
                                            alpha: .2,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.bolt_rounded,
                                              color: Color(0xffff0050),
                                            ),
                                            const SizedBox(width: 8),
                                            Flexible(
                                              child: Text(
                                                '${data['title'] ?? 'Shared a Flick'}',
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    )
                                  else
                                    Text(_chatMessageText(data)),
                                  if (data['forwarded'] == true)
                                    Text(
                                      'Forwarded',
                                      style: TextStyle(
                                        color: Colors.white.withValues(
                                          alpha: .6,
                                        ),
                                        fontSize: 11,
                                        fontStyle: FontStyle.italic,
                                      ),
                                    ),
                                  if (data['edited'] == true)
                                    Text(
                                      'Edited',
                                      style: TextStyle(
                                        color: Colors.white.withValues(
                                          alpha: .55,
                                        ),
                                        fontSize: 10,
                                      ),
                                    ),
                                  if (reactions.isNotEmpty)
                                    Wrap(
                                      spacing: 5,
                                      children: reactions.entries
                                          .where(
                                            (entry) =>
                                                entry.value is List &&
                                                (entry.value as List)
                                                    .isNotEmpty,
                                          )
                                          .map(
                                            (entry) => ActionChip(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              label: Text(
                                                '${entry.key} ${(entry.value as List).length}',
                                              ),
                                              onPressed: () => _toggleReaction(
                                                message,
                                                entry.key,
                                              ),
                                            ),
                                          )
                                          .toList(),
                                    ),
                                  const SizedBox(height: 3),
                                  Align(
                                    alignment: Alignment.bottomRight,
                                    widthFactor: 1,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          _formatChatTime(timestamp),
                                          style: TextStyle(
                                            color: Colors.white.withValues(
                                              alpha: .6,
                                            ),
                                            fontSize: 10,
                                          ),
                                        ),
                                        if (sent)
                                          Icon(
                                            data['isRead'] == true
                                                ? Icons.done_all_rounded
                                                : Icons.done_rounded,
                                            size: 13,
                                            color: data['isRead'] == true
                                                ? const Color(0xff42c5e8)
                                                : Colors.white54,
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
          SafeArea(
            child: Container(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
              color: const Color(0xff111111),
              child: !_blockStatusLoaded
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : _blockStatusFailed || _isPartnerBlocked || _blockedByPartner
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: Center(child: Text('Messaging is unavailable')),
                    )
                  : Row(
                      children: [
                        IconButton(
                          onPressed: _pickAttachment,
                          icon: const Icon(Icons.attach_file_rounded),
                          tooltip: 'Attach',
                        ),
                        Expanded(
                          child: TextField(
                            controller: _input,
                            onChanged: _handleTyping,
                            onSubmitted: (_) => _sendMessage(),
                            decoration: const InputDecoration(
                              hintText: 'Message',
                              filled: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.all(
                                  Radius.circular(24),
                                ),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          onPressed: _sendMessage,
                          icon: const Icon(
                            Icons.send_rounded,
                            color: Color(0xff6366f1),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  String _formatChatTime(Object? value) {
    final date = value is Timestamp
        ? value.toDate()
        : DateTime.tryParse('$value');
    if (date == null) return '';
    final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
    return '$hour:${date.minute.toString().padLeft(2, '0')} ${date.hour >= 12 ? 'PM' : 'AM'}';
  }

  bool _isSameChatDay(DateTime first, DateTime second) =>
      first.year == second.year &&
      first.month == second.month &&
      first.day == second.day;

  Widget _chatDateDivider(DateTime date) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(date.year, date.month, date.day);
    final difference = today.difference(day).inDays;
    final label = date.year == 1970
        ? 'Earlier'
        : difference == 0
        ? 'Today'
        : difference == 1
        ? 'Yesterday'
        : difference < 7
        ? const [
            'Monday',
            'Tuesday',
            'Wednesday',
            'Thursday',
            'Friday',
            'Saturday',
            'Sunday',
          ][date.weekday - 1]
        : '${date.day}/${date.month}/${date.year}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xff202020),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Text(
            label,
            style: TextStyle(color: Colors.grey[300], fontSize: 11),
          ),
        ),
      ),
    );
  }

  DateTime _chatMessageDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    return DateTime.tryParse('$value') ?? DateTime(1970);
  }

  String _chatMessageText(Map<String, dynamic> data) =>
      '${data['content'] ?? data['text'] ?? ''}';

  Duration? _chatMessageAge(Object? value) {
    final sentAt = switch (value) {
      Timestamp timestamp => timestamp.toDate(),
      DateTime date => date,
      _ => null,
    };
    return sentAt == null ? null : DateTime.now().difference(sentAt);
  }

  Future<void> _showMessageActions(
    QueryDocumentSnapshot<Map<String, dynamic>> message,
    Map<String, dynamic> data,
    bool sent,
  ) async {
    final age = _chatMessageAge(data['timestamp']);
    final canEdit =
        sent &&
        age != null &&
        age < const Duration(minutes: 15) &&
        (data['type'] == 'text' || data['type'] == 'story_reply');
    final canDeleteForEveryone =
        sent && age != null && age < const Duration(hours: 24);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xff171717),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: ['❤️', '👍', '😂', '😮', '😢', '🙏']
                    .map(
                      (emoji) => IconButton(
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          _toggleReaction(message, emoji);
                        },
                        icon: Text(emoji, style: const TextStyle(fontSize: 22)),
                        tooltip: 'React $emoji',
                      ),
                    )
                    .toList(),
              ),
            ),
            if (canEdit)
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('Edit message'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _editMessage(message, data);
                },
              ),
            ListTile(
              leading: const Icon(Icons.forward_rounded),
              title: const Text('Forward'),
              onTap: () {
                Navigator.pop(sheetContext);
                _forwardMessage(data);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: const Text('Delete for me'),
              onTap: () {
                Navigator.pop(sheetContext);
                _deleteMessage(message, forEveryone: false);
              },
            ),
            if (canDeleteForEveryone)
              ListTile(
                leading: const Icon(Icons.delete_forever_outlined),
                title: const Text('Delete for everyone'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _deleteMessage(message, forEveryone: true);
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleReaction(
    QueryDocumentSnapshot<Map<String, dynamic>> message,
    String emoji,
  ) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      final snapshot = await message.reference.get();
      if (!snapshot.exists) return;
      final reactions = Map<String, dynamic>.from(
        snapshot.data()?['reactions'] ?? const {},
      );
      final users = List<String>.from(reactions[emoji] ?? const <String>[]);
      await message.reference.update({
        'reactions.$emoji': users.contains(user.uid)
            ? FieldValue.arrayRemove([user.uid])
            : FieldValue.arrayUnion([user.uid]),
      });
    } catch (error) {
      _showChatNotice('Could not update reaction: $error');
    }
  }

  Future<void> _editMessage(
    QueryDocumentSnapshot<Map<String, dynamic>> message,
    Map<String, dynamic> data,
  ) async {
    final controller = TextEditingController(text: _chatMessageText(data));
    final updatedText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Edit message'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          minLines: 1,
          decoration: const InputDecoration(hintText: 'Message'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (updatedText == null || updatedText.isEmpty || !mounted) return;
    await message.reference.update({'content': updatedText, 'edited': true});
  }

  Future<void> _deleteMessage(
    QueryDocumentSnapshot<Map<String, dynamic>> message, {
    required bool forEveryone,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    try {
      if (forEveryone) {
        await message.reference.delete();
      } else {
        await message.reference.update({
          'deletedBy': FieldValue.arrayUnion([user.uid]),
        });
      }
    } catch (error) {
      _showChatNotice('Could not delete message: $error');
    }
  }

  Future<void> _forwardMessage(Map<String, dynamic> data) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final conversations = await FirebaseFirestore.instance
        .collection('conversations')
        .where('participants', arrayContains: user.uid)
        .get();
    if (!mounted) return;
    final targets = conversations.docs.where((conversation) {
      final participants = List<String>.from(
        conversation.data()['participants'] ?? const [],
      );
      return participants.any(
        (uid) => uid != user.uid && uid != widget.partnerUid,
      );
    }).toList();
    final targetUid = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xff171717),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Forward to')),
            if (targets.isEmpty)
              const ListTile(title: Text('No other conversations yet')),
            ...targets.map((conversation) {
              final conversationData = conversation.data();
              final participants = List<String>.from(
                conversationData['participants'] ?? const [],
              );
              final uid = participants.firstWhere(
                (id) => id != user.uid,
                orElse: () => '',
              );
              final details = Map<String, dynamic>.from(
                conversationData['participantDetails'] ?? const {},
              );
              final person = Map<String, dynamic>.from(
                details[uid] ?? const {},
              );
              return ListTile(
                leading: CircleAvatar(
                  backgroundImage: person['photoURL'] is String
                      ? NetworkImage(person['photoURL'])
                      : null,
                  child: person['photoURL'] == null
                      ? const Icon(Icons.person_outline)
                      : null,
                ),
                title: Text('${person['name'] ?? 'User'}'),
                onTap: uid.isEmpty
                    ? null
                    : () => Navigator.pop(sheetContext, uid),
              );
            }),
          ],
        ),
      ),
    );
    if (targetUid == null) return;

    try {
      final targetId = user.uid.compareTo(targetUid) < 0
          ? '${user.uid}_$targetUid'
          : '${targetUid}_${user.uid}';
      final forwarded = Map<String, dynamic>.from(data)
        ..remove('reactions')
        ..remove('deletedBy')
        ..['senderUid'] = user.uid
        ..['timestamp'] = FieldValue.serverTimestamp()
        ..['isRead'] = false
        ..['forwarded'] = true;
      final targetConversation = FirebaseFirestore.instance
          .collection('conversations')
          .doc(targetId);
      await targetConversation.collection('messages').add(forwarded);

      final myProfile = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();
      final targetProfile = await FirebaseFirestore.instance
          .collection('users')
          .doc(targetUid)
          .get();
      final target = targetProfile.data() ?? {};
      final preview = switch (data['type']) {
        'pdf' => '[PDF Document]',
        'image' => '[Image]',
        'flick' => 'Sent a Flick',
        _ => _chatMessageText(data),
      };
      await targetConversation.set({
        'participants': [user.uid, targetUid],
        'participantDetails': {
          user.uid: {
            'name': myProfile.data()?['name'] ?? user.displayName ?? 'User',
            'photoURL': myProfile.data()?['photoURL'] ?? user.photoURL,
          },
          targetUid: {
            'name': target['name'] ?? 'User',
            'photoURL': target['photoURL'],
          },
        },
        'lastMessage': {
          'text': preview,
          'senderUid': user.uid,
          'timestamp': FieldValue.serverTimestamp(),
          'isRead': false,
        },
      }, SetOptions(merge: true));
      _showChatNotice('Message forwarded');
    } catch (error) {
      _showChatNotice('Could not forward message: $error');
    }
  }

  Future<void> _clearChatForMe() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final messages = await FirebaseFirestore.instance
        .collection('conversations')
        .doc(_conversationId)
        .collection('messages')
        .get();
    for (var start = 0; start < messages.docs.length; start += 450) {
      final batch = FirebaseFirestore.instance.batch();
      for (final message in messages.docs.skip(start).take(450)) {
        batch.update(message.reference, {
          'deletedBy': FieldValue.arrayUnion([user.uid]),
        });
      }
      await batch.commit();
    }
    _showChatNotice('Chat cleared for you');
  }

  void _showChatNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

class _ChatPdfReaderPage extends StatefulWidget {
  const _ChatPdfReaderPage({required this.url, required this.fileName});

  final String url;
  final String fileName;

  @override
  State<_ChatPdfReaderPage> createState() => _ChatPdfReaderPageState();
}

class _ChatPdfReaderPageState extends State<_ChatPdfReaderPage> {
  late Future<Uint8List> _pdfBytes;

  @override
  void initState() {
    super.initState();
    _pdfBytes = _loadPdf();
  }

  Future<Uint8List> _loadPdf() async {
    final reference = FirebaseStorage.instance.refFromURL(widget.url);
    final bytes = await reference.getData(20 * 1024 * 1024);
    if (bytes == null || bytes.isEmpty) {
      throw const FormatException('The PDF file is empty or unavailable.');
    }
    return bytes;
  }

  void _retry() => setState(() {
    _pdfBytes = _loadPdf();
  });

  Future<void> _openExternally() async {
    final uri = Uri.tryParse(widget.url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.fileName)),
      body: FutureBuilder<Uint8List>(
        future: _pdfBytes,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError || !snapshot.hasData) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.picture_as_pdf_outlined,
                      size: 42,
                      color: Colors.redAccent,
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Unable to load this PDF.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${snapshot.error ?? 'No document data was returned.'}',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey[500], fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _retry,
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Retry'),
                        ),
                        TextButton.icon(
                          onPressed: _openExternally,
                          icon: const Icon(Icons.open_in_new_rounded),
                          label: const Text('Open externally'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }
          return PdfViewer.data(snapshot.data!, sourceName: widget.url);
        },
      ),
    );
  }
}

class _ChatImageViewerPage extends StatelessWidget {
  const _ChatImageViewerPage({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 4,
          child: Image.network(url),
        ),
      ),
    );
  }
}

class _ViyouVideoPlayerState extends State<ViyouVideoPlayer> {
  late VideoPlayerController _controller;
  VideoPlayerController? _preRollController;
  YoutubePlayerController? _youtubeController;
  late final Future<void> _ready;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _likesStream;
  Map<String, dynamic>? _preRollAd;
  String? _preRollMediaError;
  bool _adDismissed = false;
  bool _preRollImpressionCounted = false;
  bool _preRollImpressionPending = false;
  Duration? _preRollImpressionLastAttemptPosition;
  bool _videoAuthorMonetized = false;
  late final Future<List<BlogRecord>> _suggestionsFuture;

  double _playbackRate = 1.0;
  double _rateBeforeLongPress = 1.0;
  double _playerSwipeDistance = 0;
  Timer? _sleepTimer;
  Duration? _sleepTimerDuration;
  String _selectedResolution = 'Auto';
  bool _switchingResolution = false;
  bool _isFullscreen = false;
  bool _viewCounted = false;
  bool _controllerInitialized = false;
  bool _transferredToMiniPlayer = false;
  int _viewsCount = 0;

  @override
  void initState() {
    super.initState();
    if (widget.video.isFlicker) {
      _MiniPlayerManager.instance.setHidden('flickVideo', true);
    }
    _viewsCount = widget.video.viewsCount;
    _likesStream = FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.video.id)
        .snapshots();
    _ready = _initialize();
    _suggestionsFuture = _loadSuggestions();
  }

  Future<void> _initialize() async {
    final miniPlayback = _MiniPlayerManager.instance.take(widget.video.id);
    if (miniPlayback != null) {
      _controllerInitialized = miniPlayback.video != null;
      if (miniPlayback.video != null) _controller = miniPlayback.video!;
      _youtubeController = miniPlayback.youtube;
      _viewCounted = miniPlayback.viewCounted;
      _playbackRate = miniPlayback.playbackRate;
      if (_controllerInitialized) {
        _controller.addListener(_syncPlaybackState);
        _syncPlaybackState();
      }
      return;
    }
    if (_MiniPlayerManager.instance.video != null) {
      await _MiniPlayerManager.instance.close();
    }
    unawaited(
      _recordSyncedWatchHistory(
        widget.video.id,
        category: widget.video.category,
      ),
    );
    final youtubeId = [widget.video.youtubeUrl, widget.video.video]
        .whereType<String>()
        .map(YoutubePlayerController.convertUrlToId)
        .whereType<String>()
        .firstOrNull;
    if (youtubeId != null) {
      _youtubeController = YoutubePlayerController.fromVideoId(
        videoId: youtubeId,
        autoPlay: true,
      );
      _adDismissed = true;
      return;
    }

    final source = widget.video.video;
    if (!hasPlayableMediaSource(source)) {
      throw const FormatException('This video has no playable media source');
    }
    _controller = await _initializeVideoControllerWithFallback(source!);
    _controllerInitialized = true;
    _controller.addListener(_syncPlaybackState);
    _controller.setLooping(widget.video.isFlicker);
    await _controller.setPlaybackSpeed(_playbackRate);
    try {
      await _loadPreRollAd();
    } catch (error) {
      debugPrint('Pre-roll ad unavailable: $error');
      _preRollAd = null;
      _adDismissed = true;
    }
    if (_adDismissed) await _controller.play();
    _syncPlaybackState();
  }

  void _syncPlaybackState() {
    if (!mounted || !_controllerInitialized) return;
    if (!_viewCounted &&
        _controller.value.isPlaying &&
        _controller.value.position >= const Duration(seconds: 10)) {
      _viewCounted = true;
      setState(() => _viewsCount++);
      final updates = <String, FieldValue>{'views': FieldValue.increment(1)};
      if (!widget.video.isFlicker) {
        updates['longVideoViews'] = FieldValue.increment(1);
      }
      unawaited(() async {
        try {
          final firestore = FirebaseFirestore.instance;
          await firestore
              .collection('blogs')
              .doc(widget.video.id)
              .update(updates);
          final creatorUid = widget.video.authorUid;
          if (creatorUid != null && creatorUid.isNotEmpty) {
            await firestore.collection('creatorViewEvents').add({
              'creatorUid': creatorUid,
              'contentId': widget.video.id,
              'contentType': widget.video.isFlicker ? 'flick' : 'video',
              'viewedAt': FieldValue.serverTimestamp(),
            });
          }
        } on FirebaseException catch (error) {
          debugPrint('Could not record video view: ${error.message}');
        }
      }());
    }
  }

  Future<List<BlogRecord>> _loadSuggestions() async {
    final items = <BlogRecord>[];
    QueryDocumentSnapshot<Map<String, dynamic>>? lastDocument;
    var hasMore = true;
    while (hasMore && items.length < 20) {
      Query<Map<String, dynamic>> query = FirebaseFirestore.instance
          .collection('blogs')
          .orderBy('date', descending: true)
          .limit(50);
      if (lastDocument != null) query = query.startAfterDocument(lastDocument);
      final snapshot = await query.get();
      if (snapshot.docs.isEmpty) break;
      lastDocument = snapshot.docs.last;
      hasMore = snapshot.docs.length == 50;
      items.addAll(
        snapshot.docs
            .where((document) => document.data()['visibility'] != 'unlisted')
            .map(BlogRecord.fromDocument)
            .where(
              (post) =>
                  post.status == 'published' &&
                  post.id != widget.video.id &&
                  !post.isFlicker &&
                  (hasPlayableMediaSource(post.video) ||
                      (post.youtubeUrl != null &&
                          YoutubePlayerController.convertUrlToId(
                                post.youtubeUrl!,
                              ) !=
                              null)),
            ),
      );
    }

    final sameCategory =
        items.where((post) => post.category == widget.video.category).toList()
          ..sort((a, b) => b.date.compareTo(a.date));
    final otherCategories =
        items.where((post) => post.category != widget.video.category).toList()
          ..shuffle();
    return [...sameCategory, ...otherCategories].take(8).toList();
  }

  Future<void> _loadPreRollAd() async {
    final settings =
        (await FirebaseFirestore.instance
                .collection('settings')
                .doc('ads')
                .get())
            .data();
    if (settings?['showAds'] == false ||
        settings?['enablePreRollAds'] == false) {
      if (mounted) {
        setState(() {
          _preRollAd = null;
          _adDismissed = true;
        });
      }
      _controller.play();
      return;
    }
    final snapshot = await FirebaseFirestore.instance
        .collection('promotions')
        .where('status', isEqualTo: 'approved')
        .limit(30)
        .get();
    final items = snapshot.docs.map((doc) => doc.data()).toList();
    final active = ViyouPromotionHelper.filterApprovedPromotions(
      items,
      type: 'preroll',
      category: widget.video.category,
    );
    if (!mounted) return;
    setState(() {
      _preRollAd = active.isEmpty ? null : active.first;
      _adDismissed = _preRollAd == null;
      _preRollMediaError = null;
      _preRollImpressionCounted = false;
      _preRollImpressionPending = false;
      _preRollImpressionLastAttemptPosition = null;
    });
    if (_preRollAd != null) {
      _controller.pause();
      if (_preRollAd!['mediaType'] == 'video') {
        await _initializePreRollVideo(_preRollAd!);
      }
    } else {
      _controller.play();
    }
  }

  Future<void> _initializePreRollVideo(Map<String, dynamic> ad) async {
    final mediaUrl = ad['mediaData'];
    if (mediaUrl is! String || !mediaUrl.startsWith('http')) return;
    final authorUid = widget.video.authorUid;
    if (authorUid != null) {
      try {
        final author = await FirebaseFirestore.instance
            .collection('users')
            .doc(authorUid)
            .get();
        _videoAuthorMonetized = author.data()?['isMonetized'] == true;
      } on FirebaseException catch (error) {
        debugPrint(
          'Could not check video creator monetization: ${error.message}',
        );
      }
    }

    final controller = VideoPlayerController.networkUrl(Uri.parse(mediaUrl));
    _preRollController = controller;
    controller.addListener(_onPreRollVideoChanged);
    try {
      await controller.initialize();
      if (!mounted || !identical(controller, _preRollController)) return;
      await controller.setLooping(false);
      setState(() {});
      await controller.play();
    } catch (error) {
      if (!mounted || !identical(controller, _preRollController)) return;
      debugPrint('Could not play pre-roll video: $error');
      setState(() => _preRollMediaError = 'Could not play this ad video.');
    }
  }

  void _onPreRollVideoChanged() {
    final controller = _preRollController;
    if (controller == null ||
        !controller.value.isInitialized ||
        !controller.value.isPlaying ||
        controller.value.position < const Duration(seconds: 5) ||
        _preRollImpressionCounted ||
        _preRollImpressionPending) {
      return;
    }
    final ad = _preRollAd;
    if (ad != null) _recordPreRollImpression(ad);
  }

  void _recordPreRollImpression(Map<String, dynamic> ad) {
    final promotionId = '${ad['id'] ?? ''}';
    if (promotionId.isEmpty || _preRollImpressionPending) return;
    final controller = _preRollController;
    if (controller == null) return;
    final position = controller.value.position;
    final lastAttempt = _preRollImpressionLastAttemptPosition;
    if (lastAttempt != null &&
        position - lastAttempt < const Duration(seconds: 1)) {
      return;
    }
    _preRollImpressionLastAttemptPosition = position;
    _preRollImpressionPending = true;
    unawaited(() async {
      try {
        final firestore = FirebaseFirestore.instance;
        final promotionRef = firestore
            .collection('promotions')
            .doc(promotionId);
        final blogRef = firestore.collection('blogs').doc(widget.video.id);
        await firestore.runTransaction<bool>((transaction) async {
          final promotionSnapshot = await transaction.get(promotionRef);
          if (!promotionSnapshot.exists) return false;
          final promotion = promotionSnapshot.data()!;
          final served =
              (promotion['impressions_served'] as num?)?.toInt() ?? 0;
          final goal = (promotion['impressions_goal'] as num?)?.toInt() ?? 0;
          if (promotion['status'] != 'approved' ||
              (goal > 0 && served >= goal)) {
            return false;
          }
          if (_videoAuthorMonetized) {
            final blogSnapshot = await transaction.get(blogRef);
            if (!blogSnapshot.exists) return false;
            transaction.update(blogRef, {
              'adImpressions': FieldValue.increment(1),
            });
          }
          transaction.update(promotionRef, {
            'impressions_served': served + 1,
            if (goal > 0 && served + 1 >= goal) 'status': 'expired',
          });
          return true;
        });
        if (_preRollAd?['id'] == promotionId) {
          _preRollImpressionCounted = true;
        }
      } on FirebaseException catch (error) {
        debugPrint(
          'Could not record verified pre-roll impression: ${error.message}',
        );
      } finally {
        if (_preRollAd?['id'] == promotionId) {
          _preRollImpressionPending = false;
        }
      }
    }());
  }

  Future<void> _toggleLike() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Login to like this video')));
      return;
    }
    final ref = FirebaseFirestore.instance
        .collection('blogs')
        .doc(widget.video.id);
    final currentLikes = (await ref.get()).data()?['likes'];
    final alreadyLiked =
        currentLikes is List &&
        currentLikes.map((value) => '$value').contains(user.uid);
    if (currentLikes is List) {
      await ref.update({
        'likes': alreadyLiked
            ? FieldValue.arrayRemove([user.uid])
            : FieldValue.arrayUnion([user.uid]),
      });
    } else if (currentLikes is num) {
      await ref.update({'likes': FieldValue.increment(1)});
    } else {
      await ref.update({
        'likes': FieldValue.arrayUnion([user.uid]),
      });
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(alreadyLiked ? 'Like removed' : 'Video liked')),
      );
    }
  }

  Future<void> _shareVideo() async {
    final link = _viyouContentUri('watch', widget.video.id);
    await Clipboard.setData(ClipboardData(text: link.toString()));
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Video link copied')));
    }
  }

  Future<void> _reportLongVideo() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showPlayerMessage('Please login to report this video');
      return;
    }
    final reasons = [
      'Sexual content',
      'Violent or repulsive content',
      'Hateful or abusive content',
      'Harmful or dangerous acts',
      'Spam or misleading',
      'Infringes my rights',
      'Other',
    ];
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Report video'),
        children: reasons
            .map(
              (reason) => SimpleDialogOption(
                onPressed: () => Navigator.pop(dialogContext, reason),
                child: Text(reason),
              ),
            )
            .toList(),
      ),
    );
    if (!mounted || selected == null) return;
    var reason = selected;
    if (selected == 'Other') {
      if (!mounted) return;
      final controller = TextEditingController();
      reason =
          await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Tell us what is wrong'),
              content: TextField(
                controller: controller,
                autofocus: true,
                maxLines: 3,
                decoration: const InputDecoration(hintText: 'Your reason'),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () =>
                      Navigator.pop(dialogContext, controller.text.trim()),
                  child: const Text('Submit'),
                ),
              ],
            ),
          ) ??
          '';
      controller.dispose();
    }
    if (reason.trim().isEmpty) return;
    try {
      await FirebaseFirestore.instance.collection('reports').add({
        'contentType': 'video',
        'contentId': widget.video.id,
        'blogId': widget.video.id,
        'reporterUid': user.uid,
        'reason': reason.trim(),
        'date': DateTime.now().toIso8601String(),
      });
      if (mounted) _showPlayerMessage('Report submitted for review');
    } on FirebaseException catch (error) {
      if (mounted) _showPlayerMessage('Report failed: ${error.message}');
    }
  }

  Future<void> _submitLongVideoCopyrightClaim() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      _showPlayerMessage('Please login to submit a copyright claim');
      return;
    }
    final controller = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Copyright claim'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Reason or region',
            hintText: "It's my content...",
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Submit claim'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (reason == null || reason.trim().isEmpty) return;
    try {
      await FirebaseFirestore.instance.collection('copyright_claims').add({
        'contentType': 'video',
        'blogId': widget.video.id,
        'claimerUid': user.uid,
        'reason': reason.trim(),
        'date': DateTime.now().toIso8601String(),
      });
      if (mounted) _showPlayerMessage('Copyright claim submitted');
    } on FirebaseException catch (error) {
      if (mounted) _showPlayerMessage('Claim failed: ${error.message}');
    }
  }

  void _showPlayerMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  void _dismissPreRollAd() {
    if (!mounted) return;
    final preRollController = _preRollController;
    if (preRollController != null) {
      preRollController.removeListener(_onPreRollVideoChanged);
      unawaited(preRollController.dispose());
      _preRollController = null;
    }
    setState(() {
      _adDismissed = true;
      _preRollAd = null;
    });
    _controller.play();
  }

  Future<void> _setPlaybackRate(double value) async {
    _playbackRate = value;
    final youtube = _youtubeController;
    if (youtube != null) {
      await youtube.setPlaybackRate(value);
    } else {
      await _controller.setPlaybackSpeed(value);
    }
    if (mounted) setState(() {});
  }

  Future<List<double>> _availablePlaybackRates() async {
    final youtube = _youtubeController;
    if (youtube != null) {
      try {
        final rates = await youtube.availablePlaybackRates;
        if (rates.isNotEmpty) return rates;
      } catch (_) {}
    }
    return const [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
  }

  void _setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerDuration = duration;
    if (duration != null) {
      _sleepTimer = Timer(duration, _pauseForSleepTimer);
    }
    if (mounted) setState(() {});
  }

  Future<void> _pauseForSleepTimer() async {
    _sleepTimer = null;
    _sleepTimerDuration = null;
    final youtube = _youtubeController;
    if (youtube != null) {
      await youtube.pauseVideo();
    } else if (_controller.value.isInitialized) {
      await _controller.pause();
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Sleep timer paused playback')),
    );
  }

  List<MapEntry<String, String>> _availableResolutions() {
    final entries = widget.video.videoQualities.entries
        .where(
          (entry) =>
              entry.key.trim().isNotEmpty && entry.value.trim().isNotEmpty,
        )
        .toList();
    int resolutionValue(String label) =>
        int.tryParse(RegExp(r'\d+').firstMatch(label)?.group(0) ?? '') ?? 0;
    entries.sort(
      (first, second) =>
          resolutionValue(second.key).compareTo(resolutionValue(first.key)),
    );
    return entries;
  }

  Future<void> _setResolution(String quality, String? source) async {
    final targetSource = quality == 'Auto' ? widget.video.video : source;
    if (targetSource == null || targetSource.isEmpty) {
      if (quality == 'Auto' && mounted) {
        setState(() => _selectedResolution = 'Auto');
      }
      return;
    }
    if (quality == 'Auto' && _selectedResolution == 'Auto') {
      if (mounted) setState(() => _selectedResolution = 'Auto');
      return;
    }
    if (_youtubeController != null) return;

    final oldController = _controller;
    final wasPlaying = oldController.value.isPlaying;
    final position = oldController.value.position;
    if (mounted) setState(() => _switchingResolution = true);
    VideoPlayerController? replacement;
    try {
      replacement = await _initializeVideoControllerWithFallback(targetSource);
      await replacement.setLooping(widget.video.isFlicker);
      await replacement.setPlaybackSpeed(_playbackRate);
      await replacement.seekTo(position);
      replacement.addListener(_syncPlaybackState);
      oldController.removeListener(_syncPlaybackState);
      _controller = replacement;
      await oldController.dispose();
      if (wasPlaying) await replacement.play();
      if (mounted) setState(() => _selectedResolution = quality);
    } catch (error) {
      if (replacement != null && !identical(replacement, _controller)) {
        await replacement.dispose();
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not change resolution: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _switchingResolution = false);
    }
  }

  Future<void> _showPlayerSettings() async {
    var section = 'main';
    final ratesFuture = _availablePlaybackRates();
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: const Color(0xff181818),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          final youtube = _youtubeController != null;
          final resolutions = _availableResolutions();
          final sleepLabel = _sleepTimerDuration == null
              ? 'Off'
              : '${_sleepTimerDuration!.inMinutes} minutes';
          final title = switch (section) {
            'speed' => 'Playback speed',
            'sleep' => 'Sleep timer',
            'quality' => 'Quality',
            _ => 'Settings',
          };
          void goTo(String next) => setSheetState(() => section = next);
          final items = <Widget>[];

          if (section == 'main') {
            items.addAll([
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: const Text('Sleep timer'),
                trailing: _settingsValue(sleepLabel),
                onTap: () => goTo('sleep'),
              ),
              ListTile(
                leading: const Icon(Icons.speed_rounded),
                title: const Text('Playback speed'),
                trailing: _settingsValue(
                  _playbackRate == 1 ? 'Normal' : '${_playbackRate}x',
                ),
                onTap: () => goTo('speed'),
              ),
              ListTile(
                leading: const Icon(Icons.high_quality_outlined),
                title: const Text('Quality'),
                trailing: _settingsValue(
                  _switchingResolution ? 'Changing...' : _selectedResolution,
                ),
                onTap: () => goTo('quality'),
              ),
            ]);
            if (!widget.video.isFlicker) {
              items.addAll([
                ListTile(
                  leading: const Icon(Icons.flag_outlined),
                  title: const Text('Report video'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    unawaited(_reportLongVideo());
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.copyright_rounded),
                  title: const Text('Submit copyright claim'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    unawaited(_submitLongVideoCopyrightClaim());
                  },
                ),
              ]);
            }
          } else if (section == 'speed') {
            items.add(
              FutureBuilder<List<double>>(
                future: ratesFuture,
                builder: (context, snapshot) {
                  final rates = snapshot.data ?? const <double>[];
                  if (rates.isEmpty) {
                    return const ListTile(
                      title: Text('Loading available speeds...'),
                    );
                  }
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: rates.map((rate) {
                      final selected = rate == _playbackRate;
                      return ListTile(
                        title: Text(rate == 1 ? 'Normal' : '${rate}x'),
                        trailing: selected
                            ? const Icon(
                                Icons.check_rounded,
                                color: Color(0xfff59e0b),
                              )
                            : null,
                        onTap: () {
                          unawaited(_setPlaybackRate(rate));
                          goTo('main');
                        },
                      );
                    }).toList(),
                  );
                },
              ),
            );
          } else if (section == 'sleep') {
            const options = <Duration?>[
              null,
              Duration(minutes: 5),
              Duration(minutes: 10),
              Duration(minutes: 15),
              Duration(minutes: 30),
              Duration(minutes: 45),
              Duration(minutes: 60),
            ];
            items.addAll(
              options.map((duration) {
                final label = duration == null
                    ? 'Off'
                    : '${duration.inMinutes} minutes';
                final selected = duration == _sleepTimerDuration;
                return ListTile(
                  title: Text(label),
                  trailing: selected
                      ? const Icon(
                          Icons.check_rounded,
                          color: Color(0xfff59e0b),
                        )
                      : null,
                  onTap: () {
                    _setSleepTimer(duration);
                    goTo('main');
                  },
                );
              }),
            );
          } else {
            items.add(
              ListTile(
                title: const Text('Auto'),
                subtitle: Text(
                  youtube
                      ? 'YouTube adjusts quality automatically'
                      : resolutions.isEmpty
                      ? 'No alternate source qualities are available'
                      : 'Use the default video source',
                ),
                trailing: _selectedResolution == 'Auto'
                    ? const Icon(Icons.check_rounded, color: Color(0xfff59e0b))
                    : null,
                onTap: () {
                  _setResolution('Auto', null);
                  goTo('main');
                },
              ),
            );
            if (!youtube) {
              items.addAll(
                resolutions.map((entry) {
                  final selected = entry.key == _selectedResolution;
                  return ListTile(
                    title: Text(entry.key),
                    trailing: selected
                        ? const Icon(
                            Icons.check_rounded,
                            color: Color(0xfff59e0b),
                          )
                        : null,
                    onTap: () {
                      unawaited(_setResolution(entry.key, entry.value));
                      goTo('main');
                    },
                  );
                }),
              );
            }
          }

          return ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.72,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 34,
                  height: 4,
                  margin: const EdgeInsets.only(top: 8),
                  decoration: BoxDecoration(
                    color: Colors.white30,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Row(
                  children: [
                    if (section != 'main')
                      IconButton(
                        onPressed: () => goTo('main'),
                        icon: const Icon(Icons.arrow_back_rounded),
                        tooltip: 'Back to settings',
                      ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(sheetContext),
                      icon: const Icon(Icons.close_rounded),
                      tooltip: 'Close settings',
                    ),
                  ],
                ),
                const Divider(height: 1, color: Colors.white12),
                Flexible(child: ListView(shrinkWrap: true, children: items)),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _settingsValue(String value) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(value, style: TextStyle(color: Colors.grey[400])),
      const SizedBox(width: 6),
      const Icon(Icons.chevron_right_rounded),
    ],
  );

  void _togglePlayback() {
    if (_controller.value.isPlaying) {
      _controller.pause();
    } else {
      _controller.play();
    }
    if (mounted) setState(() {});
  }

  Future<void> _minimizeToMiniPlayer() async {
    if (widget.video.isFlicker) return;
    final youtube = _youtubeController;
    final native = youtube == null && _controllerInitialized
        ? _controller
        : null;
    if (native == null && youtube == null) return;
    final manager = _MiniPlayerManager.instance;
    manager.start(
      widget.video,
      videoController: native,
      youtubeController: youtube,
      isPlaying: native?.value.isPlaying ?? true,
      viewCounted: _viewCounted,
      playbackRate: _playbackRate,
    );
    final route = ModalRoute.of(context);
    _transferredToMiniPlayer = true;
    manager.setOverlaySuppressed(true);
    Navigator.pop(context);
    if (route != null) await route.completed;
    manager.setOverlaySuppressed(false);
  }

  void _onPlayerVerticalDragStart(DragStartDetails details) {
    _playerSwipeDistance = 0;
  }

  void _onPlayerVerticalDragUpdate(DragUpdateDetails details) {
    _playerSwipeDistance += details.delta.dy;
  }

  void _onPlayerVerticalDragEnd(DragEndDetails details) {
    final shouldMinimize =
        _playerSwipeDistance > 80 ||
        details.primaryVelocity != null && details.primaryVelocity! > 650;
    _playerSwipeDistance = 0;
    if (shouldMinimize) unawaited(_minimizeToMiniPlayer());
  }

  void _skipBy(int seconds) {
    final target = _controller.value.position + Duration(seconds: seconds);
    final duration = _controller.value.duration;
    final safeTarget = target < Duration.zero
        ? Duration.zero
        : target > duration
        ? duration
        : target;
    _controller.seekTo(safeTarget);
  }

  Future<void> _toggleFullscreen() async {
    final entering = !_isFullscreen;
    if (entering) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (mounted) setState(() => _isFullscreen = entering);
  }

  Widget _buildPlayerControls({
    required bool fullscreen,
    required VideoPlayerValue value,
  }) {
    final position = value.position;
    final duration = value.duration;
    final controlButtonConstraints = const BoxConstraints.tightFor(
      width: 40,
      height: 40,
    );
    return Container(
      color: Colors.black.withValues(alpha: 0.72),
      padding: EdgeInsets.fromLTRB(8, 2, 8, fullscreen ? 8 : 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Slider(
            min: 0,
            max: duration.inMilliseconds > 0
                ? duration.inMilliseconds.toDouble()
                : 1,
            value: position.inMilliseconds
                .clamp(0, duration.inMilliseconds)
                .toDouble(),
            onChanged: (value) =>
                _controller.seekTo(Duration(milliseconds: value.round())),
            activeColor: const Color(0xfff59e0b),
          ),
          Row(
            children: [
              IconButton(
                constraints: controlButtonConstraints,
                padding: EdgeInsets.zero,
                tooltip: 'Back 10 seconds',
                onPressed: () => _skipBy(-10),
                icon: const Icon(Icons.replay_10_rounded),
              ),
              IconButton(
                constraints: controlButtonConstraints,
                padding: EdgeInsets.zero,
                tooltip: 'Play or pause',
                onPressed: _togglePlayback,
                icon: Icon(
                  value.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                ),
              ),
              IconButton(
                constraints: controlButtonConstraints,
                padding: EdgeInsets.zero,
                tooltip: 'Forward 10 seconds',
                onPressed: () => _skipBy(10),
                icon: const Icon(Icons.forward_10_rounded),
              ),
              Flexible(
                child: Text(
                  '${_formatDuration(position)} / ${_formatDuration(duration)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey[200], fontSize: 12),
                ),
              ),
              IconButton(
                constraints: controlButtonConstraints,
                padding: EdgeInsets.zero,
                tooltip: 'Player settings',
                onPressed: _showPlayerSettings,
                icon: const Icon(Icons.settings_outlined),
              ),
              IconButton(
                constraints: controlButtonConstraints,
                padding: EdgeInsets.zero,
                tooltip: fullscreen ? 'Exit fullscreen' : 'Fullscreen',
                onPressed: _toggleFullscreen,
                icon: Icon(
                  fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPlayerSurface({bool fullscreen = false}) {
    final youtubeController = _youtubeController;
    if (youtubeController != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onVerticalDragStart: _onPlayerVerticalDragStart,
            onVerticalDragUpdate: _onPlayerVerticalDragUpdate,
            onVerticalDragEnd: _onPlayerVerticalDragEnd,
            child: YoutubePlayer(
              controller: youtubeController,
              aspectRatio: 16 / 9,
              autoFullScreen: true,
              enableFullScreenOnVerticalDrag: false,
            ),
          ),
          Positioned(
            top: 8,
            left: 0,
            right: 0,
            child: Center(
              child: GestureDetector(
                onVerticalDragStart: _onPlayerVerticalDragStart,
                onVerticalDragUpdate: _onPlayerVerticalDragUpdate,
                onVerticalDragEnd: _onPlayerVerticalDragEnd,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.62),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.keyboard_double_arrow_down_rounded,
                          size: 16,
                          color: Colors.white,
                        ),
                        SizedBox(width: 4),
                        Text(
                          'Swipe down to minimize',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 8,
            bottom: 48,
            child: Material(
              color: Colors.black.withValues(alpha: 0.62),
              shape: const CircleBorder(),
              child: IconButton(
                onPressed: _showPlayerSettings,
                tooltip: 'Player settings',
                icon: const Icon(Icons.settings_outlined, color: Colors.white),
              ),
            ),
          ),
        ],
      );
    }
    final aspectRatio = _controller.value.aspectRatio > 0
        ? _controller.value.aspectRatio
        : 16 / 9;
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: _controller,
      builder: (context, value, _) => LayoutBuilder(
        builder: (context, constraints) => Center(
          child: AspectRatio(
            aspectRatio: aspectRatio,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(fullscreen ? 0 : 18),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    onVerticalDragStart: _onPlayerVerticalDragStart,
                    onVerticalDragUpdate: _onPlayerVerticalDragUpdate,
                    onVerticalDragEnd: _onPlayerVerticalDragEnd,
                    onTapUp: (details) {
                      final fraction =
                          details.localPosition.dx / constraints.maxWidth;
                      if (fraction < 0.4) {
                        _skipBy(-10);
                      } else if (fraction > 0.6) {
                        _skipBy(10);
                      } else {
                        _togglePlayback();
                      }
                    },
                    onLongPressStart: (_) {
                      _rateBeforeLongPress = _playbackRate;
                      _setPlaybackRate(2.0);
                    },
                    onLongPressEnd: (_) =>
                        _setPlaybackRate(_rateBeforeLongPress),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        IgnorePointer(child: VideoPlayer(_controller)),
                        if (!value.isPlaying)
                          const Center(
                            child: Icon(
                              Icons.play_circle_fill_rounded,
                              size: 78,
                              color: Colors.white70,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _buildPlayerControls(
                      fullscreen: fullscreen,
                      value: value,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _formatDuration(Duration value) {
    final totalSeconds = value.inSeconds;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  bool _isImageSource(String? source) =>
      source != null &&
      (source.startsWith('http://') ||
          source.startsWith('https://') ||
          source.startsWith('data:image/'));

  Widget _imageSource(String? source, {BoxFit fit = BoxFit.cover}) {
    if (source == null || source.isEmpty) {
      return const ColoredBox(
        color: Color(0xff1d1d1d),
        child: Icon(Icons.play_circle_outline, color: Color(0xfff59e0b)),
      );
    }
    if (source.startsWith('data:image/')) {
      final comma = source.indexOf(',');
      if (comma > 0) {
        try {
          return Image.memory(
            base64Decode(source.substring(comma + 1)),
            fit: fit,
            errorBuilder: (_, __, ___) => const ColoredBox(
              color: Color(0xff1d1d1d),
              child: Icon(Icons.play_circle_outline, color: Color(0xfff59e0b)),
            ),
          );
        } catch (_) {
          return const ColoredBox(
            color: Color(0xff1d1d1d),
            child: Icon(Icons.play_circle_outline, color: Color(0xfff59e0b)),
          );
        }
      }
    }
    return Image.network(
      source,
      fit: fit,
      errorBuilder: (_, __, ___) => const ColoredBox(
        color: Color(0xff1d1d1d),
        child: Icon(Icons.play_circle_outline, color: Color(0xfff59e0b)),
      ),
    );
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    final preRollController = _preRollController;
    if (preRollController != null) {
      preRollController.removeListener(_onPreRollVideoChanged);
      unawaited(preRollController.dispose());
    }
    if (widget.video.isFlicker) {
      _MiniPlayerManager.instance.setHidden('flickVideo', false);
    }
    if (_isFullscreen) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (_controllerInitialized) {
      _controller.removeListener(_syncPlaybackState);
      if (!_transferredToMiniPlayer) unawaited(_controller.dispose());
    }
    if (_youtubeController != null && !_transferredToMiniPlayer) {
      _youtubeController!.close();
    }
    super.dispose();
  }

  Widget _suggestionTile(BlogRecord post) {
    final thumb = post.primaryImage;
    return GestureDetector(
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => ViyouVideoPlayer(video: post)),
      ),
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: const Color(0xff121212),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 118,
                height: 78,
                child: _isImageSource(thumb)
                    ? _imageSource(thumb, fit: BoxFit.cover)
                    : const ColoredBox(
                        color: Color(0xff1d1d1d),
                        child: Icon(
                          Icons.play_circle_outline,
                          color: Color(0xfff59e0b),
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    post.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 4),
                  InkWell(
                    onTap: post.authorUid == null
                        ? null
                        : () =>
                              _openCreatorProfilePage(context, post.authorUid),
                    child: Text(
                      '@${post.author}',
                      style: TextStyle(color: Colors.grey[400], fontSize: 12),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${post.category} • ${post.likesCount} likes',
                    style: TextStyle(color: Colors.grey[500], fontSize: 11),
                  ),
                ],
              ),
            ),
            _CreatorFollowButton(creatorUid: post.authorUid),
          ],
        ),
      ),
    );
  }

  Widget _suggestionsPanel() => FutureBuilder<List<BlogRecord>>(
    future: _suggestionsFuture,
    builder: (context, snapshot) {
      final items = snapshot.data ?? const <BlogRecord>[];
      if (items.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Up Next',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 12),
          ...items.map(_suggestionTile),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _isFullscreen
          ? null
          : AppBar(
              title: const Text('Watch'),
              backgroundColor: Colors.black,
              actions: [
                if (!widget.video.isFlicker)
                  IconButton(
                    onPressed: _minimizeToMiniPlayer,
                    tooltip: 'Minimize player',
                    icon: const Icon(Icons.picture_in_picture_alt_rounded),
                  ),
              ],
            ),
      body: FutureBuilder<void>(
        future: _ready,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Unable to play this video'),
                    const SizedBox(height: 8),
                    Text(
                      snapshot.error.toString(),
                      textAlign: TextAlign.center,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.grey[500], fontSize: 12),
                    ),
                  ],
                ),
              ),
            );
          }

          return LayoutBuilder(
            builder: (context, constraints) {
              if (_isFullscreen) {
                return ColoredBox(
                  color: Colors.black,
                  child: _buildPlayerSurface(fullscreen: true),
                );
              }
              final isWide = constraints.maxWidth >= 980;
              final mainColumn = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildPlayerSurface(),
                  const SizedBox(height: 16),
                  Text(
                    widget.video.title,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => _openCreatorProfilePage(
                            context,
                            widget.video.authorUid,
                          ),
                          borderRadius: BorderRadius.circular(24),
                          child: Row(
                            children: [
                              _CreatorAvatar(
                                creatorUid: widget.video.authorUid,
                                fallbackPhoto: widget.video.authorPhoto,
                                name: widget.video.author,
                                radius: 18,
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
                                            widget.video.author,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w700,
                                              fontSize: 15,
                                            ),
                                          ),
                                        ),
                                        if (widget.video.authorVerified)
                                          const Padding(
                                            padding: EdgeInsets.only(left: 4),
                                            child: Icon(
                                              Icons.verified_rounded,
                                              color: Color(0xff1da1f2),
                                              size: 15,
                                            ),
                                          ),
                                      ],
                                    ),
                                    Text(
                                      '${widget.video.category} • ${widget.video.date.year} • $_viewsCount views',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: Colors.grey[500],
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      _CreatorFollowButton(creatorUid: widget.video.authorUid),
                      StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                        stream: _likesStream,
                        builder: (context, snapshot) {
                          final rawLikes = snapshot.data?.data()?['likes'];
                          final count = rawLikes is List
                              ? rawLikes.length
                              : rawLikes is num
                              ? rawLikes.toInt()
                              : widget.video.likesCount;
                          final userId = FirebaseAuth.instance.currentUser?.uid;
                          final isLiked =
                              userId != null &&
                              rawLikes is List &&
                              rawLikes
                                  .map((value) => '$value')
                                  .contains(userId);
                          return FilledButton.icon(
                            onPressed: _toggleLike,
                            icon: Icon(
                              isLiked
                                  ? Icons.thumb_up_alt_rounded
                                  : Icons.thumb_up_alt_outlined,
                            ),
                            label: Text('$count'),
                          );
                        },
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        onPressed: _shareVideo,
                        icon: const Icon(Icons.share_outlined),
                        label: const Text('Share'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xff101010),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Description',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          widget.video.content.isEmpty
                              ? 'No description available for this video.'
                              : widget.video.content,
                          style: TextStyle(
                            color: Colors.grey[300],
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 18),
                  BlogComments(blog: widget.video),
                ],
              );

              final sidePanel = SizedBox(
                width: isWide ? 340 : double.infinity,
                child: _suggestionsPanel(),
              );

              return Stack(
                children: [
                  SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(
                      isWide ? 20 : 12,
                      8,
                      isWide ? 20 : 12,
                      24,
                    ),
                    child: isWide
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: mainColumn),
                              const SizedBox(width: 22),
                              sidePanel,
                            ],
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              mainColumn,
                              const SizedBox(height: 18),
                              sidePanel,
                            ],
                          ),
                  ),
                  if (_preRollAd != null && !_adDismissed)
                    Positioned.fill(
                      child: ColoredBox(
                        color: Colors.black.withValues(alpha: .72),
                        child: Center(
                          child: SizedBox(
                            width: 360,
                            child: Card(
                              child: Padding(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text(
                                      'Sponsored',
                                      style: TextStyle(
                                        color: Color(0xfff59e0b),
                                        fontSize: 12,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.2,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    if (_preRollAd!['mediaType'] == 'video')
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(12),
                                        child: SizedBox(
                                          height: 170,
                                          width: double.infinity,
                                          child:
                                              _preRollController
                                                      ?.value
                                                      .isInitialized ==
                                                  true
                                              ? FittedBox(
                                                  fit: BoxFit.cover,
                                                  child: SizedBox(
                                                    width: _preRollController!
                                                        .value
                                                        .size
                                                        .width,
                                                    height: _preRollController!
                                                        .value
                                                        .size
                                                        .height,
                                                    child: VideoPlayer(
                                                      _preRollController!,
                                                    ),
                                                  ),
                                                )
                                              : ColoredBox(
                                                  color: Color(0xff202020),
                                                  child: Center(
                                                    child:
                                                        _preRollMediaError !=
                                                            null
                                                        ? Padding(
                                                            padding:
                                                                const EdgeInsets.all(
                                                                  12,
                                                                ),
                                                            child: Text(
                                                              _preRollMediaError!,
                                                              textAlign:
                                                                  TextAlign
                                                                      .center,
                                                              style: TextStyle(
                                                                color: Colors
                                                                    .grey[300],
                                                              ),
                                                            ),
                                                          )
                                                        : const Icon(
                                                            Icons
                                                                .campaign_outlined,
                                                            size: 42,
                                                          ),
                                                  ),
                                                ),
                                        ),
                                      )
                                    else if (_preRollAd!['mediaData']
                                            is String &&
                                        ((_preRollAd!['mediaData'] as String)
                                                .startsWith('http://') ||
                                            (_preRollAd!['mediaData'] as String)
                                                .startsWith('https://') ||
                                            (_preRollAd!['mediaData'] as String)
                                                .startsWith('data:image/')))
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(12),
                                        child:
                                            (_preRollAd!['mediaData'] as String)
                                                .startsWith('data:image/')
                                            ? Image.memory(
                                                base64Decode(
                                                  (_preRollAd!['mediaData']
                                                          as String)
                                                      .substring(
                                                        (_preRollAd!['mediaData']
                                                                    as String)
                                                                .indexOf(',') +
                                                            1,
                                                      ),
                                                ),
                                                fit: BoxFit.cover,
                                                height: 170,
                                                width: double.infinity,
                                              )
                                            : Image.network(
                                                _preRollAd!['mediaData'],
                                                fit: BoxFit.cover,
                                                height: 170,
                                                width: double.infinity,
                                              ),
                                      )
                                    else
                                      SizedBox(
                                        height: 170,
                                        child: Container(
                                          decoration: const BoxDecoration(
                                            color: Color(0xff202020),
                                            borderRadius: BorderRadius.all(
                                              Radius.circular(12),
                                            ),
                                          ),
                                          child: const Center(
                                            child: Icon(
                                              Icons.campaign_outlined,
                                              size: 42,
                                            ),
                                          ),
                                        ),
                                      ),
                                    const SizedBox(height: 14),
                                    Text(
                                      '${_preRollAd!['title'] ?? 'Brand pre-roll'}',
                                      style: const TextStyle(
                                        fontSize: 20,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      'Sponsored content for ${widget.video.category}',
                                      style: TextStyle(color: Colors.grey[500]),
                                    ),
                                    const SizedBox(height: 18),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: FilledButton(
                                            onPressed: () {
                                              final url =
                                                  _preRollAd!['targetUrl'];
                                              if (url is String &&
                                                  url.isNotEmpty) {
                                                launchUrl(
                                                  Uri.parse(url),
                                                  mode: LaunchMode
                                                      .externalApplication,
                                                );
                                              }
                                            },
                                            child: const Text('Open offer'),
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        TextButton(
                                          onPressed: _dismissPreRollAd,
                                          child: const Text('Skip'),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

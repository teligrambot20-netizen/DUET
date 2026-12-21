import 'dart:async'; 
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';

/// DUET two-colour system: bright tiya (parrot teal-green) as the
/// signature colour, deep teal-ink for text and dark surfaces.
const navy = Color(0xFF0A2E2A); // deep teal-ink
const blue = Color(0xFF00A878); // tiya
const tiyaBright = Color(0xFF00C48C);
const pale = Color(0xFFDFF3EC);
const inkSoft = Color(0xFF5A7370);
const surfaceWarm = Color(0xFFF6FAF8);
const lineSoft = Color(0xFFE1ECE8);

const String workerUrl =
    'https://duet-notifications.madrasapakapul34.workers.dev';

final auth = FirebaseAuth.instance;
final db = FirebaseFirestore.instance;

final GlobalKey<NavigatorState> navigatorKey =
    GlobalKey<NavigatorState>();

final FlutterLocalNotificationsPlugin localNotifications =
    FlutterLocalNotificationsPlugin();

const AndroidNotificationChannel duetChannel =
    AndroidNotificationChannel(
  'duet_messages',
  'DUET Messages',
  description: 'Notifications for new DUET messages',
  importance: Importance.high,
);

const AndroidNotificationChannel duetCallChannel =
    AndroidNotificationChannel(
  'duet_calls',
  'DUET Calls',
  description: 'Incoming DUET calls',
  importance: Importance.max,
  playSound: true,
);

final ValueNotifier<Locale> appLocale =
    ValueNotifier<Locale>(const Locale('en'));

String? pendingNotificationChatId;
String? openingNotificationChatId;

String tr(String bn, String en) {
  return appLocale.value.languageCode == 'bn' ? bn : en;
}

Future<void> changeLanguage(String languageCode) async {
  appLocale.value = Locale(languageCode);

  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('duet_language', languageCode);
}

Future<void> loadLanguage() async {
  final prefs = await SharedPreferences.getInstance();
  final language = prefs.getString('duet_language') ?? 'en';

  appLocale.value = Locale(
    language == 'bn' ? 'bn' : 'en',
  );
}

/// A push is a call if it says so, or if it carries call details.
/// (Defensive: if the worker's data ever has type overwritten by a
/// generic value, the call must still ring outside the app.)
bool isCallData(Map<String, dynamic> data) {
  if (data['type']?.toString() == 'call') return true;
  final callId = data['callId']?.toString() ?? '';
  if (callId.isEmpty) return false;
  final callType = data['callType']?.toString() ?? '';
  return callType == 'audio' ||
      callType == 'video' ||
      (data['callerName']?.toString().isNotEmpty ?? false);
}

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(
  RemoteMessage message,
) async {
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  try {
    await loadLanguage();
  } catch (_) {}
  if (isCallData(message.data)) {
    await handleIncomingCallData(message.data);
  }
}

/// Call ids already shown as an incoming-call screen, so the Firestore
/// listener and the FCM push never ring twice for the same call.
final Set<String> handledIncomingCallIds = {};

/// Show the native incoming-call screen (system ringtone, full screen
/// over the lock screen) and tell the caller we are truly ringing.
Future<void> showIncomingCallKit({
  required String callId,
  required String callerId,
  required String callerName,
  required bool video,
}) async {
  // Ringing acknowledgement: only now may the caller see "Ringing…".
  unawaited(
    db.collection('calls').doc(callId).update({
      'calleeRinging': true,
      'ringingAt': FieldValue.serverTimestamp(),
    }).catchError((Object e) {
      debugPrint('Ringing ack failed: $e');
    }),
  );

  final params = CallKitParams(
    id: callId,
    nameCaller: callerName,
    appName: 'DUET',
    handle: video
        ? tr('ভিডিও কল', 'Video call')
        : tr('অডিও কল', 'Audio call'),
    type: video ? 1 : 0,
    duration: 45000,
    extra: <String, dynamic>{
      'callId': callId,
      'callerId': callerId,
      'callerName': callerName,
      'callType': video ? 'video' : 'audio',
    },
    missedCallNotification: NotificationParams(
      showNotification: true,
      isShowCallback: false,
      subtitle: tr('মিসড কল', 'Missed call'),
    ),
    android: AndroidParams(
      isCustomNotification: true,
      isShowLogo: false,
      textAccept: tr('ধরুন', 'Accept'),
      textDecline: tr('কাটুন', 'Decline'),
      ringtonePath: 'system_ringtone_default',
      backgroundColor: '#0A2E2A',
      actionColor: '#00A878',
      textColor: '#ffffff',
      incomingCallNotificationChannelName: 'Incoming Call',
      missedCallNotificationChannelName: 'Missed Call',
      isShowCallID: false,
      isShowFullLockedScreen: true,
    ),
  );
  await FlutterCallkitIncoming.showCallkitIncoming(params);
}

/// True when another call is already running/ringing on this phone.
/// Checks the native call list too, because the FCM background isolate
/// cannot see the main isolate's [CallManager]. Stale native calls
/// whose Firestore document already ended are cleaned up on the way.
Future<bool> isBusyWithOtherCall(String callId) async {
  final session = CallManager.instance.active.value;
  if (session != null && !session.finished) {
    return session.callId != callId;
  }
  try {
    final calls = await FlutterCallkitIncoming.activeCalls();
    for (final call in calls) {
      if (call.id.isEmpty || call.id == callId) continue;
      var live = true;
      try {
        final snap = await db.collection('calls').doc(call.id).get();
        final status = snap.data()?['status']?.toString();
        live = status == 'ringing' || status == 'accepted';
        if (!live) {
          await FlutterCallkitIncoming.endCall(call.id);
        }
      } catch (_) {
        // Cannot verify: assume the other call is real and stay busy.
      }
      if (live) return true;
    }
  } catch (e) {
    debugPrint('Active call check failed: $e');
  }
  return false;
}

/// Entry point for an incoming call from FCM data. Works whether the
/// worker sends callerName/callType or only type/callId/senderId —
/// missing details are read from the Firestore call document.
Future<void> handleIncomingCallData(Map<String, dynamic> data) async {
  final callId = data['callId']?.toString() ?? '';
  if (callId.isEmpty) return;
  if (handledIncomingCallIds.contains(callId)) return;
  if (await isBusyWithOtherCall(callId)
      .timeout(const Duration(seconds: 5), onTimeout: () => false)) {
    // Already in a call: do not ring again, tell the caller it is busy.
    try {
      await db
          .collection('calls')
          .doc(callId)
          .update({'status': 'rejected', 'busy': true});
    } catch (_) {}
    return;
  }

  var callerId = data['senderId']?.toString() ??
      data['callerId']?.toString() ??
      '';
  var callerName = data['callerName']?.toString() ?? '';
  var callType = data['callType']?.toString() ?? '';

  // Always verify the call is still ringing: the caller may have
  // hung up while this phone was closed, and a stale push must not
  // ring for a call that is already over.
  try {
    final snap = await db
        .collection('calls')
        .doc(callId)
        .get()
        .timeout(const Duration(seconds: 5));
    final doc = snap.data();
    if (doc == null) return;
    if (doc['status']?.toString() != 'ringing') {
      try {
        await FlutterCallkitIncoming.endCall(callId);
      } catch (_) {}
      return;
    }
    callerId = doc['callerId']?.toString() ?? callerId;
    callerName = doc['callerName']?.toString() ?? callerName;
    callType = doc['type']?.toString() ?? callType;
  } catch (e) {
    debugPrint('Incoming call lookup failed: $e');
    // Lookup failed (offline / auth not restored in the background
    // isolate): still ring from the push details alone.
    if (callerId.isEmpty) return;
  }
  if (callerId.isEmpty) return;
  if (callerName.isEmpty) callerName = 'DUET User';

  handledIncomingCallIds.add(callId);
  CallManager.instance.prepareIncoming(
    callId: callId,
    callerId: callerId,
    callerName: callerName,
    video: callType == 'video',
  );
  var shown = false;
  try {
    final canFullScreen =
        await FlutterCallkitIncoming.canUseFullScreenIntent()
            .timeout(const Duration(seconds: 3),
                onTimeout: () => true);
    await showIncomingCallKit(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      video: callType == 'video',
    );
    shown = canFullScreen;
  } catch (e) {
    debugPrint('showCallkitIncoming failed: $e');
  }
  if (!shown) {
    // Fallback: a full-screen-intent notification so the call still
    // appears outside the app with the phone's ringtone; tapping it
    // opens DUET straight into the incoming-call flow.
    await showIncomingCallFallback(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      video: callType == 'video',
    );
  }
}

/// Last-resort incoming-call alert via local notifications.
Future<void> showIncomingCallFallback({
  required String callId,
  required String callerId,
  required String callerName,
  required bool video,
}) async {
  try {
    const androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');
    await localNotifications.initialize(
      const InitializationSettings(android: androidSettings),
    );
    final androidPlugin =
        localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.createNotificationChannel(duetCallChannel);
    await localNotifications.show(
      callId.hashCode,
      callerName,
      video
          ? tr('ভিডিও কল আসছে…', 'Incoming video call…')
          : tr('অডিও কল আসছে…', 'Incoming audio call…'),
      NotificationDetails(
        android: AndroidNotificationDetails(
          duetCallChannel.id,
          duetCallChannel.name,
          channelDescription: duetCallChannel.description,
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.call,
          fullScreenIntent: true,
          ongoing: true,
          autoCancel: false,
          timeoutAfter: 45000,
          icon: '@mipmap/ic_launcher',
        ),
      ),
      payload:
          'call:$callId|$callerId|$callerName|${video ? 'video' : 'audio'}',
    );
  } catch (e) {
    debugPrint('Incoming call fallback failed: $e');
  }
}

/// Premium in-app sounds: soft send chime and the outgoing ringback tone.
class SoundFx {
  SoundFx._();
  static final AudioPlayer _sendPlayer = AudioPlayer();
  static final AudioPlayer _ringbackPlayer = AudioPlayer();
  static bool _ringbackOn = false;

  static Future<void> playSend() async {
    try {
      await _sendPlayer.stop();
      await _sendPlayer.play(AssetSource('sounds/send.wav'));
    } catch (e) {
      debugPrint('Send sound failed: $e');
    }
  }

  static final AudioPlayer _tonePlayer = AudioPlayer();

  /// Soft single tone when the call connects, like a normal phone.
  static Future<void> playConnect() async {
    try {
      await _tonePlayer.stop();
      await _tonePlayer.play(AssetSource('sounds/connect.wav'));
    } catch (_) {}
  }

  /// Two short descending tones when a connected call ends.
  static Future<void> playEnd() async {
    try {
      await _tonePlayer.stop();
      await _tonePlayer.play(AssetSource('sounds/end.wav'));
    } catch (_) {}
  }

  static Future<void> startRingback() async {
    if (_ringbackOn) return;
    _ringbackOn = true;
    try {
      await _ringbackPlayer.setReleaseMode(ReleaseMode.loop);
      await _ringbackPlayer.play(AssetSource('sounds/ringback.wav'));
    } catch (e) {
      _ringbackOn = false;
      debugPrint('Ringback failed: $e');
    }
  }

  static Future<void> stopRingback() async {
    if (!_ringbackOn) return;
    _ringbackOn = false;
    try {
      await _ringbackPlayer.stop();
    } catch (_) {}
  }
}

Future<void> saveFcmToken([String? refreshedToken]) async {
  try {
    final user = auth.currentUser;
    if (user == null) return;

    final token = refreshedToken ??
        await FirebaseMessaging.instance.getToken();

    if (token == null || token.isEmpty) return;

    await db
        .collection('users')
        .doc(user.uid)
        .collection('fcmTokens')
        .doc(token)
        .set({
      'token': token,
      'updatedAt': FieldValue.serverTimestamp(),
    });
  } catch (e) {
    debugPrint('FCM token save failed: $e');
  }
}

Future<void> removeCurrentFcmToken() async {
  try {
    final user = auth.currentUser;
    if (user == null) return;

    final token = await FirebaseMessaging.instance.getToken();
    if (token == null || token.isEmpty) return;

    await db
        .collection('users')
        .doc(user.uid)
        .collection('fcmTokens')
        .doc(token)
        .delete();
  } catch (e) {
    debugPrint('FCM token removal failed: $e');
  }
}

void setupTokenListeners() {
  auth.authStateChanges().listen((user) {
    if (user != null) {
      saveFcmToken();
    }
  });

  FirebaseMessaging.instance.onTokenRefresh.listen((token) {
    saveFcmToken(token);
  });
}

Future<void> sendWorkerNotification({
  required String chatId,
  required String messageId,
}) async {
  final user = auth.currentUser;
  if (user == null) return;

  HttpClient? client;

  try {
    final idToken = await user.getIdToken();
    if (idToken == null || idToken.isEmpty) return;

    client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);

    final request = await client
        .postUrl(Uri.parse(workerUrl))
        .timeout(const Duration(seconds: 20));

    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer $idToken',
    );

    request.headers.contentType = ContentType.json;

    request.write(jsonEncode({
      'chatId': chatId,
      'messageId': messageId,
    }));

    final response = await request.close().timeout(
      const Duration(seconds: 25),
    );

    final responseText =
        await response.transform(utf8.decoder).join();

    if (response.statusCode < 200 ||
        response.statusCode >= 300) {
      debugPrint(
        'DUET Worker response: ${response.statusCode} $responseText',
      );
    } else {
      debugPrint('DUET notification request successful.');
    }
  } catch (e) {
    debugPrint('DUET Worker request failed: $e');
  } finally {
    client?.close(force: true);
  }
}

Future<void> openNotificationChat(String chatId) async {
  if (chatId.isEmpty) return;

  if (auth.currentUser == null) {
    pendingNotificationChatId = chatId;
    return;
  }

  if (openingNotificationChatId == chatId) return;

  if (navigatorKey.currentContext == null) {
    pendingNotificationChatId = chatId;
    return;
  }

  openingNotificationChatId = chatId;
  pendingNotificationChatId = null;

  try {
    final chatSnapshot =
        await db.collection('chats').doc(chatId).get();

    if (!chatSnapshot.exists) return;

    final members = List<String>.from(
      chatSnapshot.data()?['participants'] ?? [],
    );

    final currentUid = auth.currentUser?.uid;

    if (currentUid == null || !members.contains(currentUid)) {
      return;
    }

    final otherUid = members.firstWhere(
      (id) => id != currentUid,
      orElse: () => '',
    );

    if (otherUid.isEmpty) return;

    final userSnapshot =
        await db.collection('users').doc(otherUid).get();

    final otherName =
        userSnapshot.data()?['name'] ?? 'DUET User';

    if (navigatorKey.currentContext == null ||
        auth.currentUser?.uid != currentUid) {
      pendingNotificationChatId = chatId;
      return;
    }

    await navigatorKey.currentState?.push(
      MaterialPageRoute(
        builder: (_) => ChatRoom(
          chatId: chatId,
          otherUid: otherUid,
          otherName: otherName,
        ),
      ),
    );
  } catch (e) {
    debugPrint('Notification chat opening failed: $e');
  } finally {
    openingNotificationChatId = null;
  }
}

Future<void> setupNotifications() async {
  const androidSettings =
      AndroidInitializationSettings('@mipmap/ic_launcher');

  const initializationSettings = InitializationSettings(
    android: androidSettings,
  );

  await localNotifications.initialize(
    initializationSettings,
    onDidReceiveNotificationResponse: (response) {
      final payload = response.payload;
      if (payload != null && payload.startsWith('call:')) {
        final parts = payload.substring(5).split('|');
        if (parts.length == 4) {
          handledIncomingCallIds.remove(parts[0]);
          unawaited(handleIncomingCallData({
            'callId': parts[0],
            'senderId': parts[1],
            'callerName': parts[2],
            'callType': parts[3],
          }));
          CallManager.instance.openCallScreen();
        }
        return;
      }
      if (payload == 'call:active') {
        CallManager.instance.openCallScreen();
        return;
      }
      if (payload != null && payload.isNotEmpty) {
        openNotificationChat(payload);
      }
    },
  );

  final androidPlugin =
      localNotifications.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  await androidPlugin?.createNotificationChannel(duetChannel);
  await androidPlugin?.createNotificationChannel(duetCallChannel);
  try {
    await androidPlugin?.requestNotificationsPermission();
  } catch (_) {}

  await FirebaseMessaging.instance.requestPermission(
    alert: true,
    badge: true,
    sound: true,
  );

  FirebaseMessaging.onMessage.listen((message) async {
    if (isCallData(message.data)) {
      await handleIncomingCallData(message.data);
      return;
    }
    final notification = message.notification;
    if (notification == null) return;

    final chatId = message.data['chatId']?.toString();

    await localNotifications.show(
      message.hashCode,
      notification.title ?? 'DUET',
      notification.body ?? '',
      NotificationDetails(
        android: AndroidNotificationDetails(
          duetChannel.id,
          duetChannel.name,
          channelDescription: duetChannel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@mipmap/ic_launcher',
        ),
      ),
      payload: chatId,
    );
  });

  FirebaseMessaging.onMessageOpenedApp.listen((message) {
    if (isCallData(message.data)) {
      handleIncomingCallData(message.data);
      return;
    }
    final chatId = message.data['chatId']?.toString();

    if (chatId != null && chatId.isNotEmpty) {
      openNotificationChat(chatId);
    }
  });

  try {
    final launch =
        await localNotifications.getNotificationAppLaunchDetails();
    final payload = launch?.notificationResponse?.payload;
    if (launch?.didNotificationLaunchApp == true &&
        payload != null &&
        payload.startsWith('call:')) {
      final parts = payload.substring(5).split('|');
      if (parts.length == 4) {
        unawaited(handleIncomingCallData({
          'callId': parts[0],
          'senderId': parts[1],
          'callerName': parts[2],
          'callType': parts[3],
        }));
      }
    }
  } catch (_) {}

  final initialMessage =
      await FirebaseMessaging.instance.getInitialMessage();

  if (initialMessage != null) {
    if (isCallData(initialMessage.data)) {
      unawaited(handleIncomingCallData(initialMessage.data));
    } else {
      final chatId = initialMessage.data['chatId']?.toString();

      if (chatId != null && chatId.isNotEmpty) {
        pendingNotificationChatId = chatId;
      }
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  FirebaseMessaging.onBackgroundMessage(
    firebaseMessagingBackgroundHandler,
  );

  await Firebase.initializeApp();
  await loadLanguage();

  await setupNotifications();
  setupTokenListeners();
  setupCallkitEvents();

  runApp(const DuetApp());
}

String cleanPhone(String value) {
  String number = value.replaceAll(RegExp(r'[^0-9]'), '');

  if (number.startsWith('880') && number.length == 13) {
    number = '0${number.substring(3)}';
  } else if (number.length == 10 && number.startsWith('1')) {
    number = '0$number';
  }

  return number;
}

String loginEmail(String phone) =>
    '$phone@duet-login.example';

String makeChatId(String a, String b) {
  final ids = [a, b]..sort();
  return '${ids[0]}_${ids[1]}';
}

String formatTime(Timestamp? timestamp) {
  if (timestamp == null) return '...';

  final date = timestamp.toDate();
  final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
  final minute = date.minute.toString().padLeft(2, '0');
  final period = date.hour >= 12 ? 'PM' : 'AM';

  return '$hour:$minute $period';
}

String formatDuration(int totalSeconds) {
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Avatar with the person's initial, in a muted tone picked from the name.
/// Looks personal and calm instead of a generic person icon everywhere.
class InitialAvatar extends StatelessWidget {
  final String name;
  final double radius;

  const InitialAvatar({super.key, required this.name, this.radius = 22});

  static const tones = <Color>[
    Color(0xFFDFF3EC),
    Color(0xFFCDEEDD),
    Color(0xFFE4F2E9),
    Color(0xFFD8EFE6),
    Color(0xFFCFE8DF),
  ];

  @override
  Widget build(BuildContext context) {
    final trimmed = name.trim();
    final initial =
        trimmed.isEmpty ? 'D' : trimmed.characters.first.toUpperCase();
    final tone = tones[trimmed.hashCode.abs() % tones.length];

    return CircleAvatar(
      radius: radius,
      backgroundColor: tone,
      child: Text(
        initial,
        style: TextStyle(
          color: navy,
          fontSize: radius * 0.8,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class DuetApp extends StatelessWidget {
  const DuetApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Locale>(
      valueListenable: appLocale,
      builder: (context, locale, child) {
        return MaterialApp(
          navigatorKey: navigatorKey,
          title: 'DUET',
          debugShowCheckedModeBanner: false,
          locale: locale,
          supportedLocales: const [
            Locale('bn'),
            Locale('en'),
          ],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: blue,
              surface: Colors.white,
            ),
            scaffoldBackgroundColor: surfaceWarm,
            appBarTheme: const AppBarTheme(
              backgroundColor: Colors.white,
              foregroundColor: navy,
              elevation: 0,
              scrolledUnderElevation: 0.5,
              surfaceTintColor: Colors.transparent,
            ),
            navigationBarTheme: NavigationBarThemeData(
              backgroundColor: Colors.white,
              indicatorColor: pale,
              elevation: 0,
              iconTheme: WidgetStateProperty.resolveWith(
                (states) => IconThemeData(
                  color: states.contains(WidgetState.selected)
                      ? blue
                      : inkSoft,
                ),
              ),
              labelTextStyle: WidgetStateProperty.resolveWith(
                (states) => TextStyle(
                  fontSize: 12,
                  fontWeight: states.contains(WidgetState.selected)
                      ? FontWeight.w600
                      : FontWeight.w400,
                  color: states.contains(WidgetState.selected)
                      ? navy
                      : inkSoft,
                ),
              ),
            ),
            cardTheme: CardThemeData(
              color: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: const BorderSide(color: Color(0xFFE4E4DE)),
              ),
            ),
            textTheme: const TextTheme(
              titleLarge: TextStyle(color: navy, fontWeight: FontWeight.w700),
              titleMedium: TextStyle(color: navy, fontWeight: FontWeight.w600),
              bodyMedium: TextStyle(color: navy, height: 1.35),
              bodySmall: TextStyle(color: inkSoft, height: 1.3),
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                backgroundColor: blue,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
            inputDecorationTheme: InputDecorationTheme(
              filled: true,
              fillColor: Colors.white,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(15),
                borderSide: const BorderSide(color: Color(0xFFE4E4DE)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(15),
                borderSide: const BorderSide(color: Color(0xFFE4E4DE)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(15),
                borderSide: const BorderSide(color: blue, width: 1.4),
              ),
            ),
            listTileTheme: const ListTileThemeData(
              contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              titleTextStyle: TextStyle(
                  color: navy, fontSize: 16, fontWeight: FontWeight.w600),
              subtitleTextStyle: TextStyle(color: inkSoft, fontSize: 13),
            ),
            pageTransitionsTheme: PageTransitionsTheme(
              builders: {
                TargetPlatform.android: FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
              },
            ),
            snackBarTheme: SnackBarThemeData(
              backgroundColor: navy,
              contentTextStyle: const TextStyle(color: Colors.white),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          builder: (context, child) {
            return Stack(
              children: [
                if (child != null) child,
                const OngoingCallBanner(),
              ],
            );
          },
          home: const AuthGate(),
        );
      },
    );
  }
}

class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: auth.authStateChanges(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        if (snapshot.hasData) {
          final pendingId = pendingNotificationChatId;

          if (pendingId != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              openNotificationChat(pendingId);
            });
          }

          return const HomeScreen();
        }

        return const LoginScreen();
      },
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final phoneController = TextEditingController();
  final passwordController = TextEditingController();
  final confirmController = TextEditingController();
  final nameController = TextEditingController();

  bool registering = false;
  bool loading = false;
  bool hidePassword = true;

  @override
  void dispose() {
    phoneController.dispose();
    passwordController.dispose();
    confirmController.dispose();
    nameController.dispose();
    super.dispose();
  }

  void showMessage(String text) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  Future<void> submit() async {
    final phone = cleanPhone(phoneController.text);
    final password = passwordController.text;

    if (phone.length != 11 || !phone.startsWith('01')) {
      showMessage(tr(
        'সঠিক ১১ সংখ্যার বাংলাদেশি মোবাইল নম্বর লিখুন।',
        'Enter a valid 11-digit Bangladesh mobile number.',
      ));
      return;
    }

    if (password.length < 6) {
      showMessage(tr(
        'পাসওয়ার্ড কমপক্ষে ৬ অক্ষরের হতে হবে।',
        'Password must be at least 6 characters.',
      ));
      return;
    }

    if (registering) {
      if (nameController.text.trim().isEmpty) {
        showMessage(tr('আপনার নাম লিখুন।', 'Enter your name.'));
        return;
      }

      if (password != confirmController.text) {
        showMessage(tr(
          'দুটি পাসওয়ার্ড মিলছে না।',
          'The passwords do not match.',
        ));
        return;
      }
    }

    setState(() => loading = true);

    try {
      if (registering) {
        final credential =
            await auth.createUserWithEmailAndPassword(
          email: loginEmail(phone),
          password: password,
        );

        final user = credential.user!;

        try {
          await db.collection('users').doc(user.uid).set({
            'uid': user.uid,
            'name': nameController.text.trim(),
            'phone': phone,
            'createdAt': FieldValue.serverTimestamp(),
          });
        } catch (e) {
          await user.delete();
          rethrow;
        }
      } else {
        final credential = await auth.signInWithEmailAndPassword(
          email: loginEmail(phone),
          password: password,
        );

        final profile = await db
            .collection('users')
            .doc(credential.user!.uid)
            .get();

        if (!profile.exists) {
          await auth.signOut();
          throw Exception(tr('এই অ্যাকাউন্টের প্রোফাইল পাওয়া যায়নি।', 'Profile not found for this account.'));
        }
      }
    } on FirebaseAuthException catch (e) {
      switch (e.code) {
        case 'email-already-in-use':
          showMessage(tr(
            'এই নম্বর দিয়ে আগে অ্যাকাউন্ট খোলা হয়েছে।',
            'An account already exists for this number.',
          ));
          break;
        case 'user-not-found':
        case 'wrong-password':
        case 'invalid-credential':
          showMessage(tr(
            'মোবাইল নম্বর অথবা পাসওয়ার্ড ভুল।',
            'Incorrect phone number or password.',
          ));
          break;
        case 'weak-password':
          showMessage(tr(
            'আরও শক্তিশালী পাসওয়ার্ড দিন।',
            'Choose a stronger password.',
          ));
          break;
        case 'network-request-failed':
          showMessage(tr(
            'ইন্টারনেট সংযোগ পরীক্ষা করুন।',
            'Check your internet connection.',
          ));
          break;
        default:
          showMessage(e.message ?? 'Account error.');
      }
    } catch (e) {
      showMessage(tr('সমস্যা হয়েছে: $e', 'Something went wrong: $e'));
    }

    if (mounted) {
      setState(() => loading = false);
    }
  }

  Widget buildField(
    TextEditingController controller,
    String hint,
    IconData icon, {
    bool obscure = false,
    TextInputType keyboard = TextInputType.text,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 13),
      child: TextField(
        controller: controller,
        obscureText: obscure,
        keyboardType: keyboard,
        decoration: InputDecoration(
          prefixIcon: Icon(icon),
          hintText: hint,
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(15),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(25),
            child: Column(
              children: [
                Container(
                  width: 88,
                  height: 88,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [tiyaBright, blue],
                    ),
                  ),
                  child: const Icon(
                    Icons.chat_bubble_outline,
                    size: 38,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 15),
                const Text(
                  'DUET',
                  style: TextStyle(
                    color: navy,
                    fontSize: 31,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 3,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  registering
                      ? 'Create your account'
                      : 'Welcome back',
                  style: const TextStyle(color: Colors.blueGrey),
                ),
                const SizedBox(height: 28),
                if (registering)
                  buildField(
                    nameController,
                    tr('আপনার নাম', 'Your name'),
                    Icons.person,
                  ),
                buildField(
                  phoneController,
                  tr('মোবাইল নম্বর', 'Mobile number'),
                  Icons.phone,
                  keyboard: TextInputType.phone,
                ),
                buildField(
                  passwordController,
                  tr('পাসওয়ার্ড', 'Password'),
                  Icons.lock,
                  obscure: hidePassword,
                ),
                if (registering)
                  buildField(
                    confirmController,
                    tr('পাসওয়ার্ড আবার লিখুন', 'Confirm password'),
                    Icons.lock_outline,
                    obscure: hidePassword,
                  ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () {
                      setState(() => hidePassword = !hidePassword);
                    },
                    child: Text(
                      hidePassword
                          ? tr('পাসওয়ার্ড দেখুন', 'Show password')
                          : tr('পাসওয়ার্ড লুকান', 'Hide password'),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: blue,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onPressed: loading ? null : submit,
                    child: loading
                        ? const SizedBox(
                            height: 22,
                            width: 22,
                            child: CircularProgressIndicator(
                              color: Colors.white,
                              strokeWidth: 2,
                            ),
                          )
                        : Text(
                            registering
                                ? tr('রেজিস্ট্রেশন', 'Register')
                                : tr('লগইন', 'Login'),
                          ),
                  ),
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: loading
                      ? null
                      : () {
                          setState(() {
                            registering = !registering;
                          });
                        },
                  child: Text(
                    registering
                        ? tr(
                            'আগে অ্যাকাউন্ট আছে? লগইন করুন',
                            'Already registered? Login',
                          )
                        : tr(
                            'নতুন অ্যাকাউন্ট খুলুন',
                            'Create a new account',
                          ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('পরীক্ষামূলক সংস্করণ • OTP ছাড়াই', 'Test version • No OTP'),
                  style: const TextStyle(
                    fontSize: 12,
                    color: Colors.blueGrey,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver {
  int selectedTab = 0;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? incomingCallSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listenForIncomingCalls();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkFullScreenPermission();
      // App may have been swiped away mid-call: clear any zombie call
      // so it ends on both phones and "busy" does not stick.
      unawaited(CallManager.instance.reconcileStaleCalls());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(CallManager.instance.reconcileStaleCalls());
    }
  }

  void _listenForIncomingCalls() {
    final uid = auth.currentUser?.uid;
    if (uid == null) return;
    incomingCallSub = db
        .collection('calls')
        .where('calleeId', isEqualTo: uid)
        .where('status', isEqualTo: 'ringing')
        .snapshots()
        .listen((snap) {
      for (final doc in snap.docs) {
        final data = doc.data();
        final created = data['createdAt'] as Timestamp?;
        if (created != null &&
            DateTime.now().difference(created.toDate()) >
                const Duration(seconds: 90)) {
          continue; // stale ring
        }
        final callerId = data['callerId']?.toString() ?? '';
        if (callerId.isEmpty) continue;
        unawaited(handleIncomingCallData({
          'callId': doc.id,
          'senderId': callerId,
          'callerName': data['callerName']?.toString() ?? 'DUET User',
          'callType': data['type']?.toString() ?? 'audio',
        }));
        return;
      }
    }, onError: (Object e) {
      debugPrint('Incoming call listen failed: $e');
    });
  }

  Future<void> _checkFullScreenPermission() async {
    try {
      final canUse =
          await FlutterCallkitIncoming.canUseFullScreenIntent();
      if (canUse || !mounted) return;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('duet_fsi_asked') == true) return;
      await prefs.setBool('duet_fsi_asked', true);
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('কল আসার স্ক্রিন', 'Incoming call screen')),
          content: Text(tr(
            'অ্যাপ বন্ধ থাকলেও কল আসার স্ক্রিন দেখাতে ফোনের সেটিংস থেকে DUET-কে "Full-screen notifications" অনুমতি দিন।',
            'To show the incoming-call screen even when the app is closed, allow "Full-screen notifications" for DUET in your phone settings.',
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('পরে', 'Later')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('সেটিংসে যান', 'Open settings')),
            ),
          ],
        ),
      );
      if (go == true) {
        await FlutterCallkitIncoming.requestFullIntentPermission();
      }
    } catch (e) {
      debugPrint('Full-screen permission check failed: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    incomingCallSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      const ChatsPage(),
      const ContactsPage(),
      const ProfilePage(),
    ];

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        title: const Text(
          'DUET',
          style: TextStyle(
            color: navy,
            fontWeight: FontWeight.w900,
            letterSpacing: 2,
          ),
        ),
      ),
      body: Column(
        children: [
          const NetworkStatusBar(),
          Expanded(
            child: IndexedStack(index: selectedTab, children: pages),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedTab,
        onDestinationSelected: (index) {
          setState(() => selectedTab = index);
        },
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.chat_bubble_outline),
            label: tr('চ্যাট', 'Chats'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.people_outline),
            label: tr('কন্টাক্ট', 'Contacts'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.person_outline),
            label: tr('প্রোফাইল', 'Profile'),
          ),
        ],
      ),
    );
  }
}

class NetworkStatusBar extends StatelessWidget {
  const NetworkStatusBar({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<ConnectivityResult>>(
      stream: Connectivity().onConnectivityChanged,
      builder: (context, snapshot) {
        final results = snapshot.data ?? [ConnectivityResult.none];

        final offline = results.isEmpty ||
            results.every((result) =>
                result == ConnectivityResult.none);

        if (!offline) return const SizedBox.shrink();

        return Container(
          width: double.infinity,
          color: Colors.orange.shade100,
          padding: const EdgeInsets.symmetric(
            vertical: 7,
            horizontal: 12,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.wifi_off, size: 16),
              const SizedBox(width: 7),
              Text(
                tr(
                  'অফলাইন — সংযোগ ফিরে এলে সিঙ্ক হবে',
                  'Offline — changes will sync when connected',
                ),
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        );
      },
    );
  }
}

class ChatsPage extends StatelessWidget {
  const ChatsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final uid = auth.currentUser!.uid;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 5),
          child: Text(
            tr('আপনার মেসেজ', 'Your messages'),
            style: const TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.bold,
              color: navy,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            tr('DUET-এর সঙ্গে যুক্ত থাকুন।', 'Stay connected with DUET.'),
            style: const TextStyle(color: Colors.blueGrey),
          ),
        ),
        const SizedBox(height: 15),
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: db
                .collection('chats')
                .where('participants', arrayContains: uid)
                .snapshots(),
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: Text(tr(
                    'চ্যাট লোড করা যায়নি।',
                    'Could not load chats.',
                  )),
                );
              }

              if (!snapshot.hasData) {
                return const Center(
                  child: CircularProgressIndicator(),
                );
              }

              final docs = snapshot.data!.docs.toList();

              docs.sort((a, b) {
                final at = a.data()['updatedAt'] as Timestamp?;
                final bt = b.data()['updatedAt'] as Timestamp?;

                return (bt?.millisecondsSinceEpoch ?? 0)
                    .compareTo(at?.millisecondsSinceEpoch ?? 0);
              });

              if (docs.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(18),
                          decoration: const BoxDecoration(
                            color: pale,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.chat_bubble_outline,
                              size: 34, color: blue),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          tr('এখনো কোনো চ্যাট নেই', 'No chats yet'),
                          style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: navy),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          tr('কন্টাক্ট থেকে মোবাইল নম্বর দিয়ে কাউকে খুঁজে কথা শুরু করুন।',
                              'Find someone by mobile number in Contacts to start talking.'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: inkSoft),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return ListView.builder(
                itemCount: docs.length,
                itemBuilder: (context, index) {
                  final chat = docs[index].data();

                  final members = List<String>.from(
                    chat['participants'] ?? [],
                  );

                  final otherUid = members.firstWhere(
                    (id) => id != uid,
                    orElse: () => '',
                  );

                  if (otherUid.isEmpty) {
                    return const SizedBox.shrink();
                  }

                  return FutureBuilder<
                      DocumentSnapshot<Map<String, dynamic>>>(
                    future: db.collection('users').doc(otherUid).get(),
                    builder: (context, userSnapshot) {
                      final user = userSnapshot.data?.data();
                      final name = user?['name'] ?? 'DUET User';

                      return RepaintBoundary(
                        child: Card(
                        color: Colors.white,
                        margin: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 5,
                        ),
                        child: ListTile(
                          leading: InitialAvatar(name: name),
                          title: Text(
                            name,
                            style: const TextStyle(
                              color: navy,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          subtitle: Text(
                            chat['lastMessage'] ??
                                tr('চ্যাট শুরু করুন', 'Start chatting'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Text(
                            formatTime(chat['updatedAt'] as Timestamp?),
                            style: const TextStyle(
                                color: inkSoft, fontSize: 11),
                          ),
                          onTap: () {
                            openChatRoom(context, otherUid, name);
                          },
                          onLongPress: () {
                            showModalBottomSheet<void>(
                              context: context,
                              showDragHandle: true,
                              builder: (sheetContext) => SafeArea(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    ListTile(
                                      leading: const Icon(Icons.chat_bubble_outline, color: blue),
                                      title: Text(tr('চ্যাট খুলুন', 'Open chat')),
                                      onTap: () {
                                        Navigator.pop(sheetContext);
                                        openChatRoom(context, otherUid, name);
                                      },
                                    ),
                                    ListTile(
                                      leading: const Icon(Icons.call_outlined, color: blue),
                                      title: Text(tr('অডিও কল', 'Audio call')),
                                      onTap: () {
                                        Navigator.pop(sheetContext);
                                        startOutgoingCall(context,
                                            otherUid: otherUid,
                                            otherName: name,
                                            video: false);
                                      },
                                    ),
                                    ListTile(
                                      leading: const Icon(Icons.videocam_outlined, color: blue),
                                      title: Text(tr('ভিডিও কল', 'Video call')),
                                      onTap: () {
                                        Navigator.pop(sheetContext);
                                        startOutgoingCall(context,
                                            otherUid: otherUid,
                                            otherName: name,
                                            video: true);
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                        ),
                      );
                    },
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

class ContactsPage extends StatefulWidget {
  const ContactsPage({super.key});

  @override
  State<ContactsPage> createState() => _ContactsPageState();
}

class _ContactsPageState extends State<ContactsPage> {
  final phoneController = TextEditingController();

  bool searching = false;
  Map<String, dynamic>? foundUser;
  String? errorText;

  @override
  void dispose() {
    phoneController.dispose();
    super.dispose();
  }

  Future<void> searchUser() async {
    final phone = cleanPhone(phoneController.text);

    if (phone.length != 11 || !phone.startsWith('01')) {
      setState(() {
        foundUser = null;
        errorText = tr(
          'সঠিক ১১ সংখ্যার মোবাইল নম্বর লিখুন।',
          'Enter a valid 11-digit phone number.',
        );
      });
      return;
    }

    setState(() {
      searching = true;
      foundUser = null;
      errorText = null;
    });

    try {
      final result = await db
          .collection('users')
          .where('phone', isEqualTo: phone)
          .limit(1)
          .get();

      if (result.docs.isEmpty) {
        errorText = tr(
          'এই নম্বরে কোনো DUET অ্যাকাউন্ট পাওয়া যায়নি।',
          'No DUET account found for this number.',
        );
      } else if (result.docs.first.id == auth.currentUser!.uid) {
        errorText = tr('এটি আপনার নিজের নম্বর।', 'This is your own number.');
      } else {
        foundUser = result.docs.first.data();
      }
    } catch (e) {
      errorText = tr('খুঁজতে সমস্যা হয়েছে: $e', 'Search failed: $e');
    }

    if (mounted) {
      setState(() => searching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr('মানুষ খুঁজুন', 'Find people'),
            style: const TextStyle(
              fontSize: 24,
              color: navy,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 15),
          TextField(
            controller: phoneController,
            keyboardType: TextInputType.phone,
            decoration: InputDecoration(
              hintText: tr('মোবাইল নম্বর লিখুন', 'Enter mobile number'),
              filled: true,
              fillColor: Colors.white,
              suffixIcon: IconButton(
                onPressed: searching ? null : searchUser,
                icon: const Icon(Icons.search),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(15),
                borderSide: BorderSide.none,
              ),
            ),
            onSubmitted: (_) => searchUser(),
          ),
          const SizedBox(height: 15),
          if (searching) const LinearProgressIndicator(),
          if (errorText != null)
            Text(
              errorText!,
              style: const TextStyle(color: Colors.red),
            ),
          if (foundUser != null)
            Card(
              color: Colors.white,
              child: ListTile(
                leading: InitialAvatar(
                  name: foundUser!['name']?.toString() ?? 'DUET User',
                ),
                title: Text(foundUser!['name'] ?? 'DUET User'),
                subtitle: Text(foundUser!['phone'] ?? ''),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: tr('অডিও কল', 'Audio call'),
                      icon: const Icon(Icons.call_outlined, color: blue),
                      onPressed: () => startOutgoingCall(context,
                          otherUid: foundUser!['uid'],
                          otherName: foundUser!['name'] ?? 'DUET User',
                          video: false),
                    ),
                    IconButton(
                      tooltip: tr('ভিডিও কল', 'Video call'),
                      icon: const Icon(Icons.videocam_outlined, color: blue),
                      onPressed: () => startOutgoingCall(context,
                          otherUid: foundUser!['uid'],
                          otherName: foundUser!['name'] ?? 'DUET User',
                          video: true),
                    ),
                    const Icon(Icons.chat, color: blue),
                  ],
                ),
                onTap: () {
                  openChatRoom(
                    context,
                    foundUser!['uid'],
                    foundUser!['name'] ?? 'DUET User',
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

Future<void> openChatRoom(
  BuildContext context,
  String otherUid,
  String otherName,
) async {
  final currentUid = auth.currentUser!.uid;
  final id = makeChatId(currentUid, otherUid);
  final members = [currentUid, otherUid]..sort();

  try {
    await db.collection('chats').doc(id).set({
      'participants': members,
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    if (!context.mounted) return;

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatRoom(
          chatId: id,
          otherUid: otherUid,
          otherName: otherName,
        ),
      ),
    );
  } catch (e) {
    if (!context.mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('চ্যাট খুলতে সমস্যা হয়েছে: $e', 'Could not open the chat: $e'))),
    );
  }
}

class ChatRoom extends StatefulWidget {
  final String chatId;
  final String otherUid;
  final String otherName;

  const ChatRoom({
    super.key,
    required this.chatId,
    required this.otherUid,
    required this.otherName,
  });

  @override
  State<ChatRoom> createState() => _ChatRoomState();
}

class _ChatRoomState extends State<ChatRoom> {
  final controller = TextEditingController();
  final scrollController = ScrollController();

  bool isNearBottom = true;
  bool firstSnapshotLoaded = false;
  bool statusUpdateRunning = false;

  int newMessagesCount = 0;

  final Set<String> knownMessageIds = {};
  final Set<String> selectedMessageIds = {};

  // Voice messages
  final AudioRecorder recorder = AudioRecorder();
  final AudioPlayer voicePlayer = AudioPlayer();
  bool hasText = false;
  bool isRecording = false;
  bool isUploadingVoice = false;
  int recordSeconds = 0;
  Timer? recordTimer;
  String? recordingPath;

  // Playback state (one voice message plays at a time)
  String? playingMessageId;
  bool isVoicePlaying = false;
  final Map<String, String> voiceFileCache = {};
  Duration voicePosition = Duration.zero;
  final List<StreamSubscription<dynamic>> voiceSubscriptions = [];

  CollectionReference<Map<String, dynamic>> get messages {
    return db
        .collection('chats')
        .doc(widget.chatId)
        .collection('messages');
  }

  String get uid => auth.currentUser!.uid;

  void showMessage(String text) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  bool isDeletedForMe(Map<String, dynamic> data) {
    final deletedFor = List<String>.from(data['deletedFor'] ?? []);
    return deletedFor.contains(uid);
  }

  bool isDeletedForEveryone(Map<String, dynamic> data) {
    return data['deletedForEveryone'] == true;
  }

  void scrollToBottom({bool clearCount = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scrollController.hasClients) return;

      scrollController.animateTo(
        scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );

      if (clearCount && newMessagesCount != 0) {
        setState(() => newMessagesCount = 0);
      }
    });
  }

  void onScroll() {
    if (!scrollController.hasClients) return;

    final position = scrollController.position;
    final nearBottom =
        position.maxScrollExtent - position.pixels < 150;

    isNearBottom = nearBottom;

    if (nearBottom && newMessagesCount > 0 && mounted) {
      setState(() => newMessagesCount = 0);
    }
  }

  void processNewMessages(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    if (!firstSnapshotLoaded) {
      firstSnapshotLoaded = true;

      for (final doc in docs) {
        knownMessageIds.add(doc.id);
      }

      if (docs.isNotEmpty) scrollToBottom();
      return;
    }

    final newDocs = docs
        .where((doc) => !knownMessageIds.contains(doc.id))
        .toList();

    if (newDocs.isEmpty) return;

    for (final doc in newDocs) {
      knownMessageIds.add(doc.id);
    }

    final ownNewMessage = newDocs.any(
      (doc) => doc.data()['senderId'] == uid,
    );

    final incomingCount = newDocs
        .where((doc) => doc.data()['senderId'] != uid)
        .length;

    if (isNearBottom || ownNewMessage) {
      scrollToBottom();
    } else if (incomingCount > 0 && mounted) {
      setState(() {
        newMessagesCount += incomingCount;
      });
    }
  }

  Future<void> updateMessageStatus(
    QuerySnapshot<Map<String, dynamic>> snapshot,
  ) async {
    if (statusUpdateRunning) return;

    statusUpdateRunning = true;

    try {
      final batch = db.batch();
      bool hasChanges = false;

      for (final doc in snapshot.docs) {
        final data = doc.data();

        if (data['senderId'] == uid ||
            data['deletedForEveryone'] == true) {
          continue;
        }

        final delivered =
            List<String>.from(data['deliveredTo'] ?? []);

        final readBy =
            List<String>.from(data['readBy'] ?? []);

        if (!delivered.contains(uid) || !readBy.contains(uid)) {
          batch.update(doc.reference, {
            'deliveredTo': FieldValue.arrayUnion([uid]),
            'readBy': FieldValue.arrayUnion([uid]),
          });

          hasChanges = true;
        }
      }

      if (hasChanges) {
        await batch.commit();
      }
    } catch (e) {
      debugPrint('Message status update failed: $e');
    } finally {
      statusUpdateRunning = false;
    }
  }

  Future<void> sendMessage() async {
    final text = controller.text.trim();
    if (text.isEmpty) return;

    controller.clear();

    try {
      final members = [uid, widget.otherUid]..sort();
      final messageRef = messages.doc();
      final batch = db.batch();

      batch.set(messageRef, {
        'senderId': uid,
        'type': 'text',
        'text': text,
        'createdAt': FieldValue.serverTimestamp(),
        'deliveredTo': [uid],
        'readBy': [uid],
        'deletedFor': <String>[],
        'deletedForEveryone': false,
      });

      batch.set(
        db.collection('chats').doc(widget.chatId),
        {
          'participants': members,
          'lastMessage': text,
          'updatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );

      // Firestore local cache-এ লেখা আগে দেখা যেতে পারে।
      // Server acknowledgement এলে Worker notification পাঠানো হবে।
      unawaited(
        batch.commit().then((_) {
          return sendWorkerNotification(
            chatId: widget.chatId,
            messageId: messageRef.id,
          );
        }).catchError((Object error) {
          debugPrint('Message sync failed: $error');
        }),
      );

      unawaited(SoundFx.playSend());
      scrollToBottom();
    } catch (e) {
      controller.text = text;
      showMessage(tr('মেসেজ পাঠানো যায়নি: $e', 'Could not send the message: $e'));
    }
  }


  Future<void> startRecording() async {
    if (isRecording || isUploadingVoice) return;

    try {
      final allowed = await recorder.hasPermission();
      if (!allowed) {
        showMessage(tr(
          'ভয়েস পাঠাতে মাইক্রোফোনের অনুমতি দিন।',
          'Allow microphone permission to send voice messages.',
        ));
        return;
      }

      final dir = await getTemporaryDirectory();
      final path =
          '${dir.path}/duet_voice_${DateTime.now().millisecondsSinceEpoch}.m4a';

      await recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          // 32 kbps mono: ~240 KB per minute, so even a full
          // 2-minute voice note stays small enough to store
          // base64-encoded inside the Firestore message document.
          bitRate: 32000,
          sampleRate: 22050,
          numChannels: 1,
        ),
        path: path,
      );

      if (!mounted) return;

      setState(() {
        isRecording = true;
        recordSeconds = 0;
        recordingPath = path;
      });

      recordTimer?.cancel();
      recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => recordSeconds++);

        // সর্বোচ্চ ২ মিনিটের ভয়েস মেসেজ।
        if (recordSeconds >= 120) {
          stopAndSendRecording();
        }
      });
    } catch (e) {
      debugPrint('Recording start failed: $e');
      showMessage(tr(
        'রেকর্ডিং শুরু করা যায়নি।',
        'Could not start recording.',
      ));
    }
  }

  Future<void> cancelRecording() async {
    recordTimer?.cancel();

    try {
      await recorder.cancel();
    } catch (e) {
      debugPrint('Recording cancel failed: $e');
    }

    final path = recordingPath;
    if (path != null) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }

    if (mounted) {
      setState(() {
        isRecording = false;
        recordSeconds = 0;
        recordingPath = null;
      });
    }
  }

  Future<void> stopAndSendRecording() async {
    if (!isRecording || isUploadingVoice) return;

    recordTimer?.cancel();
    final duration = recordSeconds;

    String? path;
    try {
      path = await recorder.stop();
    } catch (e) {
      debugPrint('Recording stop failed: $e');
    }
    path ??= recordingPath;

    if (mounted) {
      setState(() {
        isRecording = false;
        recordSeconds = 0;
        recordingPath = null;
      });
    }

    if (path == null || duration < 1) {
      showMessage(tr(
        'ভয়েস মেসেজটি খুব ছোট। আরেকটু লম্বা করে বলুন।',
        'Voice message is too short. Please record a little longer.',
      ));
      return;
    }

    setState(() => isUploadingVoice = true);

    try {
      final file = File(path);
      final bytes = await file.readAsBytes();
      final audioBase64 = base64Encode(bytes);

      // Firestore document limit is 1 MiB; keep a safe margin.
      if (audioBase64.length > 700 * 1024) {
        showMessage(tr(
          'ভয়েস মেসেজটি বেশি লম্বা হয়ে গেছে। ছোট করে আবার পাঠান।',
          'This voice message is too long. Please send a shorter one.',
        ));
        return;
      }

      final members = [uid, widget.otherUid]..sort();
      final messageRef = messages.doc();
      final batch = db.batch();

      batch.set(messageRef, {
        'senderId': uid,
        'type': 'voice',
        // Notification worker reads 'text'; voice must carry a label
        // or the worker skips it as an empty message.
        'text': '🎤 ভয়েস মেসেজ',
        'audioBase64': audioBase64,
        'durationSeconds': duration,
        'createdAt': FieldValue.serverTimestamp(),
        'deliveredTo': [uid],
        'readBy': [uid],
        'deletedFor': <String>[],
        'deletedForEveryone': false,
      });

      batch.set(
        db.collection('chats').doc(widget.chatId),
        {
          'participants': members,
          'lastMessage': '🎤 ভয়েস মেসেজ',
          'updatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );

      await batch.commit();

      unawaited(sendWorkerNotification(
        chatId: widget.chatId,
        messageId: messageRef.id,
      ));

      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}

      unawaited(SoundFx.playSend());
      scrollToBottom();
    } catch (e) {
      debugPrint('Voice message send failed: $e');
      showMessage(tr(
        'ভয়েস মেসেজ পাঠানো যায়নি। ইন্টারনেট পরীক্ষা করে আবার চেষ্টা করুন।',
        'Could not send the voice message. Check your connection and try again.',
      ));
    } finally {
      if (mounted) {
        setState(() => isUploadingVoice = false);
      }
    }
  }

  Future<String> voiceFileFor(String messageId, String audioBase64) async {
    final cached = voiceFileCache[messageId];
    if (cached != null && await File(cached).exists()) {
      return cached;
    }

    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/duet_voice_play_$messageId.m4a');
    await file.writeAsBytes(base64Decode(audioBase64), flush: true);
    voiceFileCache[messageId] = file.path;
    return file.path;
  }

  Future<void> toggleVoicePlayback(
    String messageId,
    String audioBase64,
  ) async {
    try {
      if (playingMessageId == messageId && isVoicePlaying) {
        await voicePlayer.pause();
        return;
      }

      if (playingMessageId == messageId && !isVoicePlaying) {
        await voicePlayer.resume();
        return;
      }

      await voicePlayer.stop();
      final filePath = await voiceFileFor(messageId, audioBase64);
      if (!mounted) return;

      setState(() {
        playingMessageId = messageId;
        voicePosition = Duration.zero;
      });

      await voicePlayer.play(DeviceFileSource(filePath));
    } catch (e) {
      debugPrint('Voice playback failed: $e');
      showMessage(tr(
        'ভয়েস মেসেজটি চালানো যায়নি।',
        'Could not play this voice message.',
      ));
    }
  }

  Widget buildVoiceContent(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
    Map<String, dynamic> data,
    bool mine,
  ) {
    final audioBase64 = data['audioBase64']?.toString() ?? '';
    final durationSeconds = (data['durationSeconds'] as num?)?.toInt() ?? 0;
    final isThis = playingMessageId == doc.id;
    final playing = isThis && isVoicePlaying;
    final shownSeconds = isThis && voicePosition.inSeconds > 0
        ? voicePosition.inSeconds
        : durationSeconds;

    // Deterministic little bars so every voice note has a calm waveform look.
    final seed = doc.id.hashCode.abs();
    final bars = List<double>.generate(
      22,
      (i) => 6.0 + ((seed >> (i % 16)) % 13),
    );

    final fg = mine ? Colors.white : navy;
    final barColor = mine ? Colors.white70 : inkSoft;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: audioBase64.isEmpty
              ? null
              : () => toggleVoicePlayback(doc.id, audioBase64),
          customBorder: const CircleBorder(),
          child: CircleAvatar(
            radius: 20,
            backgroundColor: mine ? Colors.white : pale,
            child: Icon(
              playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: blue,
              size: 24,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 22,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  for (final height in bars)
                    Container(
                      width: 3,
                      height: height,
                      margin: const EdgeInsets.only(right: 2.5),
                      decoration: BoxDecoration(
                        color: barColor,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 3),
            Text(
              formatDuration(shownSeconds),
              style: TextStyle(
                color: mine ? Colors.white70 : inkSoft,
                fontSize: 11,
              ),
            ),
          ],
        ),
        const SizedBox(width: 4),
        Icon(Icons.mic_none_rounded, size: 16, color: fg.withValues(alpha: 0.6)),
      ],
    );
  }

  Future<void> copyMessage(String text) async {
    if (text.isEmpty) return;

    await Clipboard.setData(ClipboardData(text: text));

    showMessage(tr('মেসেজ কপি হয়েছে।', 'Message copied.'));
  }

  Future<void> editMessage(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    final data = doc.data();

    if (data['senderId'] != uid ||
        data['deletedForEveryone'] == true) {
      return;
    }

    final createdAt = data['createdAt'] as Timestamp?;

    if (createdAt == null ||
        DateTime.now().difference(createdAt.toDate()) >
            const Duration(hours: 1)) {
      showMessage(tr(
        '১ ঘণ্টার পর মেসেজ Edit করা যাবে না।',
        'Messages can only be edited within 1 hour.',
      ));
      return;
    }

    final editController = TextEditingController(
      text: data['text'] ?? '',
    );

    final editedText = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(tr('মেসেজ Edit', 'Edit message')),
          content: TextField(
            controller: editController,
            autofocus: true,
            maxLines: 5,
            decoration: InputDecoration(
              hintText: tr('মেসেজ লিখুন', 'Enter message'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(tr('বাতিল', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(
                  dialogContext,
                  editController.text.trim(),
                );
              },
              child: Text(tr('সেভ', 'Save')),
            ),
          ],
        );
      },
    );

    editController.dispose();

    if (editedText == null || editedText.isEmpty) return;

    try {
      await doc.reference.update({
        'text': editedText,
        'isEdited': true,
        'editedAt': FieldValue.serverTimestamp(),
      });

      showMessage(tr('মেসেজ আপডেট হয়েছে।', 'Message updated.'));
    } catch (e) {
      showMessage('Edit failed: $e');
    }
  }

  Future<void> deleteForMe(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) async {
    if (docs.isEmpty) return;

    try {
      // Firestore batch-এর সীমা এড়াতে 400টি করে আপডেট।
      for (var start = 0; start < docs.length; start += 400) {
        final end = (start + 400 < docs.length)
            ? start + 400
            : docs.length;

        final batch = db.batch();

        for (final doc in docs.sublist(start, end)) {
          batch.update(doc.reference, {
            'deletedFor': FieldValue.arrayUnion([uid]),
          });
        }

        await batch.commit();
      }

      if (mounted) {
        setState(() => selectedMessageIds.clear());
      }

      showMessage(tr(
        'আপনার চ্যাট থেকে মেসেজ মুছে দেওয়া হয়েছে।',
        'Messages removed from your chat.',
      ));
    } catch (e) {
      showMessage('Delete failed: $e');
    }
  }

  Future<void> deleteForEveryone(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    final data = doc.data();

    if (data['senderId'] != uid) {
      showMessage(tr(
        'শুধু নিজের মেসেজ সবার জন্য মুছতে পারবেন।',
        'You can only delete your own messages for everyone.',
      ));
      return;
    }

    if (data['deletedForEveryone'] == true) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(tr('সবার জন্য Delete?', 'Delete for everyone?')),
          content: Text(tr(
            'এই মেসেজটি দুইজনের চ্যাট থেকেই মুছে যাবে।',
            'This message will be removed from both chats.',
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('বাতিল', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('Delete', 'Delete')),
            ),
          ],
        );
      },
    );

    if (confirm != true) return;

    try {
      await doc.reference.update({
        'text': '',
        'audioBase64': '',
        'deletedForEveryone': true,
        'deletedAt': FieldValue.serverTimestamp(),
      });

      showMessage(tr(
        'সবার জন্য মেসেজ মুছে দেওয়া হয়েছে।',
        'Message deleted for everyone.',
      ));
    } catch (e) {
      showMessage('Delete failed: $e');
    }
  }

  Future<void> showMessageActions(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) async {
    final data = doc.data();
    final mine = data['senderId'] == uid;
    final deleted = isDeletedForEveryone(data);
    final text = data['text']?.toString() ?? '';

    final createdAt = data['createdAt'] as Timestamp?;
    final canEdit = mine &&
        !deleted &&
        data['type'] != 'voice' &&
        createdAt != null &&
        DateTime.now().difference(createdAt.toDate()) <=
            const Duration(hours: 1);

    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!deleted && text.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.copy),
                  title: Text(tr('Copy', 'Copy')),
                  onTap: () => Navigator.pop(sheetContext, 'copy'),
                ),
              if (canEdit)
                ListTile(
                  leading: const Icon(Icons.edit),
                  title: Text(tr('Edit', 'Edit')),
                  onTap: () => Navigator.pop(sheetContext, 'edit'),
                ),
              ListTile(
                leading: const Icon(Icons.check_circle_outline),
                title: Text(tr('Select', 'Select')),
                onTap: () => Navigator.pop(sheetContext, 'select'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(tr('Delete for me', 'Delete for me')),
                onTap: () => Navigator.pop(sheetContext, 'deleteMe'),
              ),
              if (mine && !deleted)
                ListTile(
                  leading: const Icon(
                    Icons.delete_forever,
                    color: Colors.red,
                  ),
                  title: Text(
                    tr('Delete for everyone', 'Delete for everyone'),
                    style: const TextStyle(color: Colors.red),
                  ),
                  onTap: () =>
                      Navigator.pop(sheetContext, 'deleteEveryone'),
                ),
            ],
          ),
        );
      },
    );

    if (!mounted || action == null) return;

    switch (action) {
      case 'copy':
        await copyMessage(text);
        break;
      case 'edit':
        await editMessage(doc);
        break;
      case 'select':
        setState(() {
          selectedMessageIds.add(doc.id);
        });
        break;
      case 'deleteMe':
        await deleteForMe([doc]);
        break;
      case 'deleteEveryone':
        await deleteForEveryone(doc);
        break;
    }
  }

  Future<void> deleteSelected(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) async {
    final selected = docs
        .where((doc) => selectedMessageIds.contains(doc.id))
        .toList();

    if (selected.isEmpty) return;

    await deleteForMe(selected);
  }

  Widget buildMessageBubble(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data();

    if (isDeletedForMe(data)) {
      return const SizedBox.shrink();
    }

    final mine = data['senderId'] == uid;
    final deleted = isDeletedForEveryone(data);
    final text = data['text']?.toString() ?? '';

    final delivered =
        List<String>.from(data['deliveredTo'] ?? []);

    final readBy =
        List<String>.from(data['readBy'] ?? []);

    final seen = readBy.contains(widget.otherUid);
    final received = delivered.contains(widget.otherUid);

    final timestamp = data['createdAt'] as Timestamp?;
    final selected = selectedMessageIds.contains(doc.id);

    return Align(
      alignment: mine
          ? Alignment.centerRight
          : Alignment.centerLeft,
      child: GestureDetector(
        onTap: () {
          if (selectedMessageIds.isNotEmpty) {
            setState(() {
              if (selected) {
                selectedMessageIds.remove(doc.id);
              } else {
                selectedMessageIds.add(doc.id);
              }
            });
          } else if (!deleted) {
            copyMessage(text);
          }
        },
        onLongPress: () {
          if (selectedMessageIds.isNotEmpty) {
            setState(() {
              selectedMessageIds.add(doc.id);
            });
          } else {
            showMessageActions(doc);
          }
        },
        child: Container(
          constraints: const BoxConstraints(maxWidth: 300),
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
          decoration: BoxDecoration(
            color: selected
                ? const Color(0xFFDFF3EC)
                : mine
                    ? blue
                    : Colors.white,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(18),
              topRight: const Radius.circular(18),
              bottomLeft: Radius.circular(mine ? 18 : 6),
              bottomRight: Radius.circular(mine ? 6 : 18),
            ),
            border: selected
                ? Border.all(color: blue, width: 1.5)
                : mine
                    ? null
                    : Border.all(color: lineSoft),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (deleted)
                Text(
                  tr('এই মেসেজটি মুছে ফেলা হয়েছে',
                      'This message was deleted'),
                  style: TextStyle(
                    color: mine ? Colors.white70 : Colors.blueGrey,
                    fontStyle: FontStyle.italic,
                  ),
                )
              else if (data['type'] == 'voice')
                buildVoiceContent(doc, data, mine)
              else
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    text,
                    style: TextStyle(
                      color: mine ? Colors.white : navy,
                      fontSize: 15,
                      height: 1.35,
                    ),
                  ),
                ),
              const SizedBox(height: 5),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (data['isEdited'] == true && !deleted) ...[
                    Text(
                      tr('Edited', 'Edited'),
                      style: TextStyle(
                        color: mine ? Colors.white70 : Colors.blueGrey,
                        fontSize: 10,
                      ),
                    ),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    formatTime(timestamp),
                    style: TextStyle(
                      color: mine ? Colors.white70 : Colors.blueGrey,
                      fontSize: 10,
                    ),
                  ),
                  if (mine && !deleted) ...[
                    const SizedBox(width: 5),
                    Icon(
                      seen
                          ? Icons.done_all
                          : received
                              ? Icons.done_all
                              : Icons.check,
                      size: 15,
                      color: seen
                          ? Color(0xFFB9F0DC)
                          : Colors.white70,
                    ),
                  ],
                ],
              ),
              if (mine && seen && !deleted)
                const Text(
                  'Seen',
                  style: TextStyle(
                    color: Color(0xFFB9F0DC),
                    fontSize: 10,
                  ),
                ),
              if (doc.metadata.hasPendingWrites)
                Text(
                  tr('Pending', 'Pending'),
                  style: TextStyle(
                    color: mine ? Colors.white70 : Colors.orange,
                    fontSize: 10,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    scrollController.addListener(onScroll);

    controller.addListener(() {
      final nowHasText = controller.text.trim().isNotEmpty;
      if (nowHasText != hasText && mounted) {
        setState(() => hasText = nowHasText);
      }
    });

    voiceSubscriptions.add(
      voicePlayer.onPlayerStateChanged.listen((state) {
        if (!mounted) return;
        setState(() {
          isVoicePlaying = state == PlayerState.playing;
          if (state == PlayerState.completed ||
              state == PlayerState.stopped) {
            playingMessageId = null;
            voicePosition = Duration.zero;
          }
        });
      }),
    );

    voiceSubscriptions.add(
      voicePlayer.onPositionChanged.listen((position) {
        if (!mounted || playingMessageId == null) return;
        setState(() => voicePosition = position);
      }),
    );
  }

  @override
  void dispose() {
    scrollController.removeListener(onScroll);
    recordTimer?.cancel();
    for (final sub in voiceSubscriptions) {
      sub.cancel();
    }
    voicePlayer.dispose();
    recorder.dispose();
    controller.dispose();
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        leading: selectedMessageIds.isNotEmpty
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () {
                  setState(() => selectedMessageIds.clear());
                },
              )
            : null,
        title: selectedMessageIds.isNotEmpty
            ? Text('${selectedMessageIds.length} selected')
            : Row(
                children: [
                  InitialAvatar(name: widget.otherName, radius: 19),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      widget.otherName,
                      style: const TextStyle(
                        color: navy,
                        fontSize: 17,
                      ),
                    ),
                  ),
                ],
              ),
        actions: [
          if (selectedMessageIds.isEmpty) ...[
            IconButton(
              tooltip: tr('অডিও কল', 'Audio call'),
              icon: const Icon(Icons.call_outlined, color: blue),
              onPressed: () => startOutgoingCall(context,
                  otherUid: widget.otherUid,
                  otherName: widget.otherName,
                  video: false),
            ),
            IconButton(
              tooltip: tr('ভিডিও কল', 'Video call'),
              icon: const Icon(Icons.videocam_outlined, color: blue),
              onPressed: () => startOutgoingCall(context,
                  otherUid: widget.otherUid,
                  otherName: widget.otherName,
                  video: true),
            ),
          ],
          if (selectedMessageIds.isNotEmpty)
            IconButton(
              tooltip: tr('Delete for me', 'Delete for me'),
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                final snapshot = await messages.get();
                await deleteSelected(snapshot.docs);
              },
            ),
        ],
      ),
      body: Column(
        children: [
          const NetworkStatusBar(),
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: messages.orderBy('createdAt').snapshots(),
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(
                    child: Text(tr(
                      'মেসেজ লোড করা যায়নি।',
                      'Could not load messages.',
                    )),
                  );
                }

                if (!snapshot.hasData) {
                  return const Center(
                    child: CircularProgressIndicator(),
                  );
                }

                final docs = snapshot.data!.docs;

                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;

                  processNewMessages(docs);

                  if (mounted) {
                    updateMessageStatus(snapshot.data!);
                  }
                });

                final visibleDocs = docs.where((doc) {
                  return !isDeletedForMe(doc.data());
                }).toList();

                if (visibleDocs.isEmpty) {
                  return Center(
                    child: Text(
                      tr(
                        'কথোপকথন শুরু করুন',
                        'Start a conversation',
                      ),
                      style: const TextStyle(color: Colors.blueGrey),
                    ),
                  );
                }

                return Stack(
                  children: [
                    ListView.builder(
                      controller: scrollController,
                      padding: const EdgeInsets.all(15),
                      itemCount: visibleDocs.length,
                      itemBuilder: (context, index) {
                        return RepaintBoundary(
                          child: buildMessageBubble(visibleDocs[index]),
                        );
                      },
                    ),
                    if (newMessagesCount > 0)
                      Positioned(
                        bottom: 14,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: blue,
                              foregroundColor: Colors.white,
                              elevation: 5,
                            ),
                            onPressed: () => scrollToBottom(),
                            icon: const Icon(Icons.arrow_downward),
                            label: Text(
                              '$newMessagesCount ${tr('নতুন মেসেজ', 'New messages')}',
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: isRecording
                  ? Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(
                          color: lineSoft,
                        ),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 10,
                            height: 10,
                            decoration: const BoxDecoration(
                              color: Color(0xFFC0453E),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            formatDuration(recordSeconds),
                            style: const TextStyle(
                              color: navy,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              tr(
                                'রেকর্ড হচ্ছে...',
                                'Recording...',
                              ),
                              style: const TextStyle(color: inkSoft),
                            ),
                          ),
                          IconButton(
                            tooltip: tr('বাতিল', 'Cancel'),
                            onPressed: cancelRecording,
                            icon: const Icon(
                              Icons.delete_outline,
                              color: Color(0xFFC0453E),
                            ),
                          ),
                          CircleAvatar(
                            radius: 23,
                            backgroundColor: blue,
                            child: IconButton(
                              tooltip: tr('পাঠান', 'Send'),
                              onPressed: stopAndSendRecording,
                              icon: const Icon(
                                Icons.send_rounded,
                                color: Colors.white,
                                size: 20,
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: controller,
                            minLines: 1,
                            maxLines: 5,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => sendMessage(),
                            decoration: InputDecoration(
                              hintText: tr(
                                'মেসেজ লিখুন...',
                                'Write a message...',
                              ),
                              hintStyle:
                                  const TextStyle(color: inkSoft),
                              filled: true,
                              fillColor: Colors.white,
                              contentPadding:
                                  const EdgeInsets.symmetric(
                                horizontal: 17,
                                vertical: 12,
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(25),
                                borderSide: const BorderSide(
                                  color: Color(0xFFE4E4DE),
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(25),
                                borderSide: const BorderSide(
                                  color: blue,
                                  width: 1.2,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        CircleAvatar(
                          radius: 24,
                          backgroundColor: blue,
                          child: isUploadingVoice
                              ? const SizedBox(
                                  height: 20,
                                  width: 20,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2,
                                  ),
                                )
                              : IconButton(
                                  tooltip: hasText
                                      ? tr('পাঠান', 'Send')
                                      : tr(
                                          'ভয়েস মেসেজ',
                                          'Voice message',
                                        ),
                                  onPressed: hasText
                                      ? sendMessage
                                      : startRecording,
                                  icon: Icon(
                                    hasText
                                        ? Icons.send_rounded
                                        : Icons.mic_none_rounded,
                                    color: Colors.white,
                                  ),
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
}

class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key});

  @override
  Widget build(BuildContext context) {
    final uid = auth.currentUser!.uid;

    return FutureBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      future: db.collection('users').doc(uid).get(),
      builder: (context, snapshot) {
        final user = snapshot.data?.data();
        final name = user?['name']?.toString() ?? 'DUET User';

        return ListView(
          padding: const EdgeInsets.fromLTRB(18, 22, 18, 28),
          children: [
            Text(
              tr('প্রোফাইল', 'Profile'),
              style: const TextStyle(
                fontSize: 25,
                fontWeight: FontWeight.bold,
                color: navy,
              ),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(22),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [navy, blue],
                ),
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 34,
                    backgroundColor: Colors.white,
                    child: Text(
                      name.trim().isEmpty
                          ? 'D'
                          : name.trim().characters.first.toUpperCase(),
                      style: const TextStyle(
                        color: blue,
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 21,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          user?['phone']?.toString() ?? '',
                          style: const TextStyle(color: Colors.white70),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 26),
            Text(
              tr('সেটিংস', 'Settings'),
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: navy,
              ),
            ),
            const SizedBox(height: 10),
            Card(
              color: Colors.white,
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.language, color: blue),
                    title: Text(tr('অ্যাপের ভাষা', 'App language')),
                    subtitle: Text(
                      appLocale.value.languageCode == 'bn'
                          ? 'বাংলা'
                          : 'English',
                    ),
                    trailing: DropdownButton<String>(
                      value: appLocale.value.languageCode,
                      underline: const SizedBox.shrink(),
                      items: const [
                        DropdownMenuItem(
                          value: 'en',
                          child: Text('English'),
                        ),
                        DropdownMenuItem(
                          value: 'bn',
                          child: Text('বাংলা'),
                        ),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          changeLanguage(value);
                        }
                      },
                    ),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(
                      Icons.fullscreen,
                      color: blue,
                    ),
                    title: Text(tr(
                      'কল আসার স্ক্রিনের অনুমতি',
                      'Incoming call screen permission',
                    )),
                    subtitle: Text(tr(
                      'অ্যাপ বন্ধ থাকলেও কল ধরার স্ক্রিন দেখানোর জন্য',
                      'Shows the answer screen even when the app is closed',
                    )),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      try {
                        final canUse = await FlutterCallkitIncoming
                            .canUseFullScreenIntent();
                        if (!context.mounted) return;
                        if (canUse) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(tr(
                                'অনুমতি ইতিমধ্যে দেওয়া আছে।',
                                'Permission is already granted.',
                              )),
                            ),
                          );
                        } else {
                          await FlutterCallkitIncoming
                              .requestFullIntentPermission();
                        }
                      } catch (e) {
                        debugPrint('FSI permission failed: $e');
                      }
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Card(
              color: Colors.white,
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.call_outlined, color: blue),
                    title: Text(
                        tr('অডিও ও ভিডিও কল', 'Audio & video calls')),
                    subtitle: Text(tr(
                        'চ্যাট খুলে উপরের কল বাটন থেকে কল করুন।',
                        'Open a chat and use the call buttons at the top.')),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.info_outline, color: blue),
                    title: const Text('DUET'),
                    subtitle: Text(tr(
                        'বাংলাদেশ থেকে তৈরি মেসেজিং অ্যাপ • সংস্করণ 1.0.0',
                        'Messaging app made in Bangladesh • Version 1.0.0')),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFFC0392B),
                side: const BorderSide(color: Color(0xFFE8CFCB)),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: () async {
                if (CallManager.instance.active.value != null) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(tr(
                        'কল চলছে — আগে কল শেষ করুন।',
                        'A call is in progress — end it first.',
                      )),
                    ),
                  );
                  return;
                }
                await removeCurrentFcmToken();
                await auth.signOut();
              },
              icon: const Icon(Icons.logout),
              label: Text(tr('লগআউট', 'Logout')),
            ),
          ],
        );
      },
    );
  }
}

// ============================================================
// Audio / video calling (WebRTC + Firestore signaling)
//
// Firestore schema:
//   calls/{callId}
//     callerId, calleeId, callerName,
//     type: 'audio' | 'video',
//     status: 'ringing' | 'accepted' | 'rejected' | 'ended' | 'missed',
//     offer: {type, sdp}, answer: {type, sdp},
//     createdAt: serverTimestamp
//   calls/{callId}/callerCandidates/{autoId}  {candidate, sdpMid, sdpMLineIndex}
//   calls/{callId}/calleeCandidates/{autoId}  {candidate, sdpMid, sdpMLineIndex}
// ============================================================

/// TURN relay servers. Without TURN, calls between phones on mobile
/// data (CGNAT / symmetric NAT) often ring and get accepted but stay
/// stuck on "Connecting…" because no direct peer-to-peer path exists.
/// These are the Open Relay Project's free public TURN servers
/// (shared/public credentials — fine for now, but a private TURN
/// account should replace them before a public launch).
const List<Map<String, dynamic>> extraIceServers = [
  {
    'urls': [
      'turn:openrelay.metered.ca:80',
      'turn:openrelay.metered.ca:443',
      'turn:openrelay.metered.ca:443?transport=tcp',
      'turns:openrelay.metered.ca:443?transport=tcp',
    ],
    'username': 'openrelayproject',
    'credential': 'openrelayproject',
  },
];

Map<String, dynamic> callIceConfig() {
  return {
    'iceServers': [
      {
        'urls': [
          'stun:stun.l.google.com:19302',
          'stun:stun1.l.google.com:19302',
          'stun:stun2.l.google.com:19302',
          'stun:stun.cloudflare.com:3478',
          'stun:openrelay.metered.ca:80',
        ],
      },
      ...extraIceServers,
    ],
    'sdpSemantics': 'unified-plan',
    'iceCandidatePoolSize': 10,
    'bundlePolicy': 'max-bundle',
    'rtcpMuxPolicy': 'require',
  };
}

/// Ask the notification worker to ring the callee (fire-and-forget).
/// Worker payload: POST {type: 'call', callId} with Bearer Firebase ID token.
Future<void> sendCallNotification(String callId) async {
  final user = auth.currentUser;
  if (user == null) return;
  HttpClient? client;
  try {
    final idToken = await user.getIdToken();
    if (idToken == null || idToken.isEmpty) return;
    client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    final request = await client
        .postUrl(Uri.parse(workerUrl))
        .timeout(const Duration(seconds: 15));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $idToken');
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'type': 'call', 'callId': callId}));
    final response = await request.close().timeout(const Duration(seconds: 15));
    await response.drain<void>();
  } catch (e) {
    debugPrint('Call notification failed: $e');
  } finally {
    client?.close(force: true);
  }
}

/// Holds the one active call (if any) outside the navigation stack, so
/// leaving the call screen — or the app — never loses the call.
class CallManager {
  CallManager._();
  static final CallManager instance = CallManager._();

  final ValueNotifier<CallSession?> active =
      ValueNotifier<CallSession?>(null);

  bool get isBusy => active.value != null;

  /// Create (but do not answer) the session for an incoming call that
  /// is ringing on the native call screen.
  CallSession? prepareIncoming({
    required String callId,
    required String callerId,
    required String callerName,
    required bool video,
  }) {
    final current = active.value;
    if (current != null) {
      return current.callId == callId ? current : null;
    }
    final session = CallSession(
      isCaller: false,
      otherUid: callerId,
      otherName: callerName,
      video: video,
      callId: callId,
    );
    active.value = session;
    // Only the main isolate (with a UI) runs the session; in the FCM
    // background isolate the accept event recreates it on app launch.
    if (navigatorKey.currentContext != null) {
      unawaited(session.start());
    }
    return session;
  }

  void openCallScreen() {
    final session = active.value;
    if (session == null || session.screenVisible || session.finished) {
      return;
    }
    final navigator = navigatorKey.currentState;
    if (navigator == null) {
      // App may still be launching after accepting from the call screen.
      var tries = 0;
      Timer.periodic(const Duration(milliseconds: 400), (timer) {
        tries++;
        final nav = navigatorKey.currentState;
        if (nav != null &&
            active.value == session &&
            !session.screenVisible &&
            !session.finished) {
          timer.cancel();
          nav.push(
            MaterialPageRoute(
              fullscreenDialog: true,
              builder: (_) => CallScreen(session: session),
            ),
          );
        } else if (tries > 15 || session.finished) {
          timer.cancel();
        }
      });
      return;
    }
    navigator.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => CallScreen(session: session),
      ),
    );
  }

  void clearIfSame(CallSession session) {
    if (active.value == session) {
      active.value = null;
    }
  }

  bool _reconciling = false;

  /// Clean up calls left behind when the app was swiped away/killed
  /// mid-call, so ending a call on one phone always ends it on the
  /// other too — no zombie banner/notification, no stuck "busy".
  /// Main isolate only (needs a UI context); the FCM background
  /// isolate must never end a call the main isolate is running.
  Future<void> reconcileStaleCalls() async {
    if (_reconciling) return;
    if (navigatorKey.currentContext == null) return;
    final uid = auth.currentUser?.uid;
    if (uid == null) return;
    _reconciling = true;
    try {
      final session = active.value;
      // Our own session: if the other side already ended it while we
      // were away, tear it down locally as well.
      if (session != null && !session.finished && session.callId != null) {
        try {
          final snap = await session.callRef.get();
          final status = snap.data()?['status']?.toString();
          if (!snap.exists ||
              status == 'ended' ||
              status == 'rejected' ||
              status == 'missed') {
            session.finish();
          }
        } catch (_) {}
      }
      final liveId = active.value?.callId;

      // Native call UI left over from a killed process.
      try {
        final calls = await FlutterCallkitIncoming.activeCalls();
        for (final call in calls) {
          if (call.id.isEmpty || call.id == liveId) continue;
          try {
            final snap = await db.collection('calls').doc(call.id).get();
            final data = snap.data();
            final status = data?['status']?.toString();
            final created = data?['createdAt'] as Timestamp?;
            final staleRing = status == 'ringing' &&
                created != null &&
                DateTime.now().difference(created.toDate()) >
                    const Duration(seconds: 90);
            if (!snap.exists ||
                status == 'ended' ||
                status == 'rejected' ||
                status == 'missed' ||
                staleRing) {
              if (staleRing) {
                await db
                    .collection('calls')
                    .doc(call.id)
                    .update({'status': 'missed'}).catchError((_) {});
              }
              await FlutterCallkitIncoming.endCall(call.id);
            } else if (status == 'accepted') {
              // Media peer died with the old process: end it for both.
              await db
                  .collection('calls')
                  .doc(call.id)
                  .update({'status': 'ended'}).catchError((_) {});
              await FlutterCallkitIncoming.endCall(call.id);
            }
            // Fresh ringing: leave the incoming screen as it is.
          } catch (e) {
            debugPrint('Stale call cleanup failed: $e');
          }
        }
      } catch (e) {
        debugPrint('Active calls lookup failed: $e');
      }

      // Firestore calls involving me that no local session owns:
      // accepted ones lost their peer when the app was killed, and
      // outgoing ringing ones have nobody left to talk to.
      for (final field in ['callerId', 'calleeId']) {
        try {
          final snap = await db
              .collection('calls')
              .where(field, isEqualTo: uid)
              .where('status', isEqualTo: 'accepted')
              .get();
          for (final doc in snap.docs) {
            if (doc.id == liveId) continue;
            await doc.reference
                .update({'status': 'ended'}).catchError((_) {});
            try {
              await FlutterCallkitIncoming.endCall(doc.id);
            } catch (_) {}
          }
        } catch (e) {
          debugPrint('Stale accepted call cleanup failed: $e');
        }
      }
      try {
        final snap = await db
            .collection('calls')
            .where('callerId', isEqualTo: uid)
            .where('status', isEqualTo: 'ringing')
            .get();
        for (final doc in snap.docs) {
          if (doc.id == liveId) continue;
          final created = doc.data()['createdAt'] as Timestamp?;
          if (created != null &&
              DateTime.now().difference(created.toDate()) <
                  const Duration(seconds: 90)) {
            continue; // possibly just started elsewhere; leave it
          }
          await doc.reference
              .update({'status': 'missed'}).catchError((_) {});
          try {
            await FlutterCallkitIncoming.endCall(doc.id);
          } catch (_) {}
        }
      } catch (e) {
        debugPrint('Stale ringing call cleanup failed: $e');
      }
    } finally {
      _reconciling = false;
    }
  }
}

/// Set a call's status only while it is still ringing/accepted, so a
/// late hang-up never overwrites rejected/missed/ended.
Future<void> updateCallStatusIfLive(String callId, String status) async {
  try {
    final ref = db.collection('calls').doc(callId);
    final snap = await ref.get();
    final current = snap.data()?['status']?.toString();
    if (current == 'ringing' || current == 'accepted') {
      await ref.update({'status': status});
    }
  } catch (_) {}
}

/// Native call-screen events (accept / decline / hang up / timeout),
/// including when the app was closed and the call woke it up.
void setupCallkitEvents() {
  FlutterCallkitIncoming.onEvent.listen((event) async {
    if (event == null) return;
    debugPrint('Callkit event: ${event.eventName}');

    if (event is CallEventActionCallAccept) {
      final extra = event.callKitParams.extra ?? {};
      final callId =
          extra['callId']?.toString() ?? event.callKitParams.id;
      final callerId = extra['callerId']?.toString() ?? '';
      final callerName =
          extra['callerName']?.toString() ?? 'DUET User';
      final video = extra['callType']?.toString() == 'video';
      if (callId.isEmpty || callerId.isEmpty) return;

      var session = CallManager.instance.active.value;
      if (session == null || session.callId != callId) {
        session = CallManager.instance.prepareIncoming(
          callId: callId,
          callerId: callerId,
          callerName: callerName,
          video: video,
        );
      }
      if (session == null) return;
      CallManager.instance.openCallScreen();
      await session.accept();
    } else if (event is CallEventActionCallDecline) {
      final extra = event.callKitParams.extra ?? {};
      final callId =
          extra['callId']?.toString() ?? event.callKitParams.id;
      handledIncomingCallIds.remove(callId);
      final session = CallManager.instance.active.value;
      if (session != null && session.callId == callId) {
        await session.decline(fromCallkit: true);
      } else if (callId.isNotEmpty) {
        try {
          await db
              .collection('calls')
              .doc(callId)
              .update({'status': 'rejected'});
        } catch (_) {}
      }
    } else if (event is CallEventActionCallEnded) {
      final extra = event.callKitParams.extra ?? {};
      final callId =
          extra['callId']?.toString() ?? event.callKitParams.id;
      handledIncomingCallIds.remove(callId);
      final session = CallManager.instance.active.value;
      if (session != null &&
          session.callId == callId &&
          !session.finished) {
        await session.endCall(fromCallkit: true);
      } else if (callId.isNotEmpty) {
        // Hung up from the notification after the app was killed and
        // relaunched: still end it on the other phone too.
        await updateCallStatusIfLive(callId, 'ended');
      }
    } else if (event is CallEventActionCallTimeout) {
      handledIncomingCallIds.remove(event.id);
      final session = CallManager.instance.active.value;
      if (session != null &&
          session.callId == event.id &&
          !session.accepted) {
        session.finish(fromCallkit: true);
      }
      if (event.id.isNotEmpty && (session == null || !session.accepted)) {
        await updateCallStatusIfLive(event.id, 'missed');
      }
    }
  });
}

Future<void> startOutgoingCall(
  BuildContext context, {
  required String otherUid,
  required String otherName,
  required bool video,
}) async {
  await CallManager.instance.reconcileStaleCalls();
  if (!context.mounted) return;
  if (CallManager.instance.isBusy) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(tr(
          'একটা কল চলছে — আগে সেটা শেষ করে তারপর নতুন কল করুন।',
          'A call is already in progress — end it before starting another.',
        )),
      ),
    );
    return;
  }
  final session = CallSession(
    isCaller: true,
    otherUid: otherUid,
    otherName: otherName,
    video: video,
  );
  CallManager.instance.active.value = session;
  unawaited(session.start());
  Navigator.push(
    context,
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => CallScreen(session: session),
    ),
  );
}

/// One call's full state and WebRTC plumbing. Lives in [CallManager],
/// independent of any screen, so back/minimise never ends the call.
class CallSession extends ChangeNotifier {
  CallSession({
    required this.isCaller,
    required this.otherUid,
    required this.otherName,
    required this.video,
    this.callId,
  }) : status = isCaller ? 'calling' : 'incoming';

  final bool isCaller;
  final String otherUid;
  final String otherName;
  final bool video;
  String? callId;

  /// calling | ringing | incoming | accepted | connected | ended
  String status;
  bool accepted = false;
  bool accepting = false;
  bool muted = false;
  bool speakerOn = false;
  bool cameraOn = true;
  bool finished = false;
  bool screenVisible = false;
  int elapsedSeconds = 0;

  final localRenderer = RTCVideoRenderer();
  final remoteRenderer = RTCVideoRenderer();
  RTCPeerConnection? pc;
  MediaStream? localStream;

  Timer? ringTimer;
  Timer? elapsedTimer;
  Timer? disconnectTimer;
  Timer? connectTimer;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? callSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? candidateSub;
  final Set<String> seenCandidates = {};
  bool remoteDescriptionSet = false;
  final List<RTCIceCandidate> pendingCandidates = [];
  bool _started = false;
  bool _logWritten = false;
  Completer<void>? _ready;

  String get uid => auth.currentUser?.uid ?? '';
  String get chatId => makeChatId(uid, otherUid);
  DocumentReference<Map<String, dynamic>> get callRef =>
      db.collection('calls').doc(callId);
  String get myCandidates =>
      isCaller ? 'callerCandidates' : 'calleeCandidates';
  String get theirCandidates =>
      isCaller ? 'calleeCandidates' : 'callerCandidates';

  String get statusText {
    switch (status) {
      case 'connected':
        return formatDuration(elapsedSeconds);
      case 'accepted':
        return tr('যুক্ত হচ্ছে…', 'Connecting…');
      case 'ringing':
        return tr('রিং হচ্ছে…', 'Ringing…');
      case 'incoming':
        return video
            ? tr('ভিডিও কল আসছে…', 'Incoming video call…')
            : tr('অডিও কল আসছে…', 'Incoming audio call…');
      default:
        return tr('কল দেওয়া হচ্ছে…', 'Calling…');
    }
  }

  /// Ask listeners (banner / call screen) to rebuild.
  void refresh() => notifyListeners();

  String get bannerText {
    if (status == 'connected' || status == 'accepted') {
      final label = video
          ? tr('ভিডিও কলে আছেন', 'In video call')
          : tr('অডিও কলে আছেন', 'In audio call');
      return '$label • ${formatDuration(elapsedSeconds)}';
    }
    return '${otherName.isEmpty ? 'DUET' : otherName} • $statusText';
  }

  Future<void> start() async {
    if (_started) return _ready?.future;
    _started = true;
    _ready = Completer<void>();
    speakerOn = video;
    try {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      if (isCaller) {
        await _startOutgoing();
      } else {
        _listenToCall();
        ringTimer = Timer(const Duration(seconds: 50), () {
          if (!accepted) finish();
        });
      }
    } catch (e) {
      debugPrint('Call start failed: $e');
    } finally {
      if (!(_ready?.isCompleted ?? true)) _ready?.complete();
      notifyListeners();
    }
  }

  void _snack(String message) {
    final context = navigatorKey.currentContext;
    if (context != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<bool> _setupPeer() async {
    unawaited(SoundFx.stopRingback());
    try {
      localStream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': video
            ? {
                'facingMode': 'user',
                'width': {'ideal': 640},
                'height': {'ideal': 480},
              }
            : false,
      });
    } catch (e) {
      debugPrint('getUserMedia failed: $e');
      _snack(tr(
        'মাইক্রোফোন/ক্যামেরার অনুমতি পাওয়া যায়নি।',
        'Microphone/camera permission was not granted.',
      ));
      return false;
    }
    localRenderer.srcObject = localStream;

    pc = await createPeerConnection(callIceConfig());
    for (final track in localStream!.getTracks()) {
      await pc!.addTrack(track, localStream!);
    }
    pc!.onIceCandidate = (candidate) {
      if (callId == null) return;
      callRef.collection(myCandidates).add({
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      }).catchError((Object e) {
        debugPrint('ICE candidate write failed: $e');
        return callRef.collection(myCandidates).doc();
      });
    };
    pc!.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        remoteRenderer.srcObject = event.streams.first;
        notifyListeners();
      }
    };
    pc!.onConnectionState = (state) {
      debugPrint('Call connection state: $state');
      if (finished) return;
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          disconnectTimer?.cancel();
          disconnectTimer = null;
          _onConnected();
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          // Other phone may have swiped the app away or lost network.
          // Give it a short grace period to reconnect, then end the
          // call cleanly on both sides instead of hanging forever.
          disconnectTimer ??= Timer(const Duration(seconds: 10), () {
            if (!finished) {
              _snack(tr('সংযোগ বিচ্ছিন্ন — কল শেষ হয়েছে।',
                  'Connection lost — call ended.'));
              unawaited(endCall(newStatus: 'ended'));
            }
          });
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
          disconnectTimer?.cancel();
          if (accepted || isCaller) {
            unawaited(endCall(newStatus: 'ended'));
          } else {
            unawaited(decline());
          }
          break;
        default:
          break;
      }
    };
    pc!.onIceConnectionState = (state) {
      debugPrint('Call ICE state: $state');
      if (finished) return;
      if (state ==
              RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state ==
              RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        disconnectTimer?.cancel();
        disconnectTimer = null;
        _onConnected();
        return;
      }
      if (state ==
          RTCIceConnectionState.RTCIceConnectionStateFailed) {
        disconnectTimer?.cancel();
        if (accepted || isCaller) {
          unawaited(endCall(newStatus: 'ended'));
        } else {
          unawaited(decline());
        }
      }
    };
    try {
      await Helper.setSpeakerphoneOn(speakerOn);
    } catch (_) {}
    return true;
  }

  /// Never sit on "Connecting…" forever: if media does not connect
  /// shortly after the call is accepted, end with a clear message.
  void _armConnectTimeout() {
    connectTimer?.cancel();
    connectTimer = Timer(const Duration(seconds: 35), () {
      if (finished || status == 'connected') return;
      _snack(tr(
        'নেটওয়ার্ক সমস্যার কারণে কল যুক্ত হয়নি। ভালো ইন্টারনেটে আবার চেষ্টা করুন।',
        'The call could not connect due to a network problem. Please try again on a better connection.',
      ));
      unawaited(endCall(newStatus: 'ended'));
    });
  }

  void _onConnected() {
    connectTimer?.cancel();
    connectTimer = null;
    unawaited(SoundFx.stopRingback());
    unawaited(SoundFx.playConnect());
    HapticFeedback.mediumImpact();
    ringTimer?.cancel();
    if (status == 'connected') return;
    status = 'connected';
    elapsedTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      elapsedSeconds++;
      notifyListeners();
    });
    if (callId != null) {
      unawaited(
        FlutterCallkitIncoming.setCallConnected(callId!)
            .catchError((Object e) {
          debugPrint('setCallConnected failed: $e');
        }),
      );
    }
    notifyListeners();
  }

  Future<void> _startOutgoing() async {
    final ref = db.collection('calls').doc();
    callId = ref.id;
    String myName = 'DUET User';
    try {
      final me = await db.collection('users').doc(uid).get();
      myName = me.data()?['name']?.toString() ?? myName;
    } catch (_) {}
    try {
      await ref.set({
        'callerId': uid,
        'calleeId': otherUid,
        'callerName': myName,
        'type': video ? 'video' : 'audio',
        'status': 'ringing',
        'calleeRinging': false,
        'createdAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('Call create failed: $e');
      _snack(tr('কল শুরু করা যায়নি।', 'Could not start the call.'));
      finish();
      return;
    }
    // Ongoing-call notification in the shade (not swipe-dismissible).
    unawaited(
      FlutterCallkitIncoming.startCall(
        CallKitParams(
          id: callId!,
          nameCaller: otherName,
          appName: 'DUET',
          handle: video
              ? tr('ভিডিও কল', 'Video call')
              : tr('অডিও কল', 'Audio call'),
          type: video ? 1 : 0,
          extra: <String, dynamic>{
            'callId': callId,
            'callerId': otherUid,
            'callerName': otherName,
            'callType': video ? 'video' : 'audio',
          },
          callingNotification: NotificationParams(
            showNotification: true,
            isShowCallback: true,
            subtitle: tr('কল দেওয়া হচ্ছে…', 'Calling…'),
            callbackText: tr('কল শেষ করুন', 'Hang up'),
          ),
          android: const AndroidParams(
            isCustomNotification: true,
            isShowLogo: false,
            backgroundColor: '#0A2E2A',
            actionColor: '#00A878',
            textColor: '#ffffff',
            isShowCallID: false,
          ),
        ),
      ).catchError((Object e) {
        debugPrint('startCall notification failed: $e');
      }),
    );
    if (!await _setupPeer()) {
      await ref.update({'status': 'ended'}).catchError((_) {});
      finish();
      return;
    }
    _listenToCall();
    _listenToCandidates();
    try {
      final offer = await pc!.createOffer();
      await pc!.setLocalDescription(offer);
      await ref.update({
        'offer': {'type': offer.type, 'sdp': offer.sdp},
      });
    } catch (e) {
      debugPrint('Offer failed: $e');
      await endCall(newStatus: 'ended');
      return;
    }
    unawaited(sendCallNotification(callId!));
    ringTimer = Timer(const Duration(seconds: 45), () {
      if (!accepted) endCall(newStatus: 'missed');
    });
    notifyListeners();
  }

  void _listenToCall() {
    if (callId == null) return;
    callSub = callRef.snapshots().listen((snap) async {
      final data = snap.data();
      if (data == null || finished) return;
      final remoteStatus = data['status']?.toString() ?? '';

      // The other phone is truly ringing now.
      if (isCaller &&
          status == 'calling' &&
          remoteStatus == 'ringing' &&
          data['calleeRinging'] == true) {
        status = 'ringing';
        unawaited(SoundFx.startRingback());
        notifyListeners();
      }

      if (isCaller &&
          remoteStatus == 'accepted' &&
          !accepted &&
          data['answer'] is Map) {
        accepted = true;
        status = 'accepted';
        _armConnectTimeout();
        unawaited(SoundFx.stopRingback());
        ringTimer?.cancel();
        final answer = Map<String, dynamic>.from(data['answer'] as Map);
        try {
          await pc?.setRemoteDescription(RTCSessionDescription(
            answer['sdp']?.toString(),
            answer['type']?.toString(),
          ));
          remoteDescriptionSet = true;
          await _flushPendingCandidates();
        } catch (e) {
          debugPrint('Set answer failed: $e');
        }
        notifyListeners();
      } else if (remoteStatus == 'rejected' ||
          remoteStatus == 'ended' ||
          remoteStatus == 'missed') {
        if (!finished) {
          _snack(
            remoteStatus == 'rejected'
                ? tr('কলটি প্রত্যাখ্যান করা হয়েছে।',
                    'The call was declined.')
                : tr('কল শেষ হয়েছে।', 'The call has ended.'),
          );
        }
        finish();
      }
    });
  }

  void _listenToCandidates() {
    if (callId == null) return;
    candidateSub =
        callRef.collection(theirCandidates).snapshots().listen((snap) async {
      for (final doc in snap.docs) {
        if (!seenCandidates.add(doc.id)) continue;
        final d = doc.data();
        final candidate = RTCIceCandidate(
          d['candidate']?.toString(),
          d['sdpMid']?.toString(),
          (d['sdpMLineIndex'] as num?)?.toInt(),
        );
        // Candidates can arrive before the remote description is set
        // (e.g. callee candidates racing ahead of the answer). Adding
        // them then fails and they would be lost, so queue them.
        if (!remoteDescriptionSet || pc == null) {
          pendingCandidates.add(candidate);
          continue;
        }
        try {
          await pc?.addCandidate(candidate);
        } catch (e) {
          debugPrint('Add ICE candidate failed: $e');
        }
      }
    });
  }

  Future<void> _flushPendingCandidates() async {
    final queued = List<RTCIceCandidate>.from(pendingCandidates);
    pendingCandidates.clear();
    for (final candidate in queued) {
      try {
        await pc?.addCandidate(candidate);
      } catch (e) {
        debugPrint('Add queued ICE candidate failed: $e');
      }
    }
  }

  Future<void> accept() async {
    if (accepted || accepting || finished) return;
    accepting = true;
    ringTimer?.cancel();
    await start();
    if (finished) return;
    // Caller may have hung up while this phone was closed/ringing.
    try {
      final snap = await callRef.get();
      final remoteStatus = snap.data()?['status']?.toString();
      if (!snap.exists ||
          remoteStatus == 'ended' ||
          remoteStatus == 'rejected' ||
          remoteStatus == 'missed') {
        accepting = false;
        finish();
        return;
      }
    } catch (_) {
      // Offline check failed: try to accept anyway.
    }
    if (!await _setupPeer()) {
      accepting = false;
      await decline();
      return;
    }
    accepted = true;
    status = 'accepted';
    _armConnectTimeout();
    notifyListeners();
    try {
      final snap = await callRef.get();
      final offer = snap.data()?['offer'];
      if (offer is Map) {
        final o = Map<String, dynamic>.from(offer);
        await pc!.setRemoteDescription(RTCSessionDescription(
          o['sdp']?.toString(),
          o['type']?.toString(),
        ));
        remoteDescriptionSet = true;
        await _flushPendingCandidates();
      }
      _listenToCandidates();
      final answer = await pc!.createAnswer();
      await pc!.setLocalDescription(answer);
      await callRef.update({
        'status': 'accepted',
        'answer': {'type': answer.type, 'sdp': answer.sdp},
      });
    } catch (e) {
      debugPrint('Accept failed: $e');
      await endCall(newStatus: 'ended');
    }
  }

  Future<void> decline({bool fromCallkit = false}) async {
    ringTimer?.cancel();
    try {
      if (callId != null) {
        await callRef.update({'status': 'rejected'});
      }
    } catch (_) {}
    finish(fromCallkit: fromCallkit);
  }

  Future<void> endCall({
    String newStatus = 'ended',
    bool fromCallkit = false,
  }) async {
    if (finished) return;
    try {
      if (callId != null) {
        await callRef.update({'status': newStatus});
      }
    } catch (_) {}
    await _writeCallLog(newStatus);
    finish(fromCallkit: fromCallkit);
  }

  Future<void> _writeCallLog(String endStatus) async {
    if (!isCaller || _logWritten || uid.isEmpty) return;
    _logWritten = true;
    final label = video
        ? tr('📹 ভিডিও কল', '📹 Video call')
        : tr('📞 অডিও কল', '📞 Audio call');
    final suffix = endStatus == 'missed'
        ? tr(' (সাড়া মেলেনি)', ' (no answer)')
        : elapsedSeconds > 0
            ? ' • ${formatDuration(elapsedSeconds)}'
            : '';
    try {
      final members = [uid, otherUid]..sort();
      final batch = db.batch();
      final msgRef = db
          .collection('chats')
          .doc(chatId)
          .collection('messages')
          .doc();
      batch.set(msgRef, {
        'senderId': uid,
        'type': 'text',
        'text': '$label$suffix',
        'createdAt': FieldValue.serverTimestamp(),
        'deliveredTo': [uid],
        'readBy': [uid],
        'deletedFor': <String>[],
        'deletedForEveryone': false,
      });
      batch.set(
        db.collection('chats').doc(chatId),
        {
          'participants': members,
          'lastMessage': '$label$suffix',
          'updatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
      await batch.commit();
    } catch (e) {
      debugPrint('Call log write failed: $e');
    }
  }

  void toggleMute() {
    muted = !muted;
    for (final t in localStream?.getAudioTracks() ?? []) {
      t.enabled = !muted;
    }
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    speakerOn = !speakerOn;
    try {
      await Helper.setSpeakerphoneOn(speakerOn);
    } catch (_) {}
    notifyListeners();
  }

  void toggleCamera() {
    cameraOn = !cameraOn;
    for (final t in localStream?.getVideoTracks() ?? []) {
      t.enabled = cameraOn;
    }
    notifyListeners();
  }

  Future<void> flipCamera() async {
    final tracks = localStream?.getVideoTracks() ?? [];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  /// Local teardown only. [fromCallkit] means the native call UI has
  /// already closed itself, so we must not tell it to end again.
  void finish({bool fromCallkit = false}) {
    if (finished) return;
    final wasConnected = status == 'connected' || accepted;
    finished = true;
    status = 'ended';
    unawaited(SoundFx.stopRingback());
    if (wasConnected) {
      unawaited(SoundFx.playEnd());
    }
    ringTimer?.cancel();
    elapsedTimer?.cancel();
    disconnectTimer?.cancel();
    connectTimer?.cancel();
    callSub?.cancel();
    candidateSub?.cancel();
    localStream?.getTracks().forEach((t) => t.stop());
    localStream?.dispose();
    pc?.close();
    pc?.dispose();
    localRenderer.srcObject = null;
    remoteRenderer.srcObject = null;
    if (callId != null) {
      handledIncomingCallIds.remove(callId);
      if (!fromCallkit) {
        unawaited(
          FlutterCallkitIncoming.endCall(callId!).catchError((Object e) {
            debugPrint('endCall (callkit) failed: $e');
          }),
        );
      }
    }
    CallManager.instance.clearIfSame(this);
    notifyListeners();
  }

  @override
  void dispose() {
    localRenderer.dispose();
    remoteRenderer.dispose();
    super.dispose();
  }
}

/// Always-on-top banner while a call runs and its screen is not open.
/// Tap to return to the call; the red button ends it.
class OngoingCallBanner extends StatelessWidget {
  const OngoingCallBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CallSession?>(
      valueListenable: CallManager.instance.active,
      builder: (context, session, _) {
        if (session == null) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: session,
          builder: (context, _) {
            if (session.finished || session.screenVisible) {
              return const SizedBox.shrink();
            }
            return SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: CallManager.instance.openCallScreen,
                    child: Ink(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        gradient: const LinearGradient(
                          colors: [navy, blue],
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: navy.withValues(alpha: 0.25),
                            blurRadius: 14,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              session.video
                                  ? Icons.videocam
                                  : Icons.call,
                              color: Colors.white,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                session.bannerText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            Text(
                              tr('ফিরে যান', 'Return'),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                            const SizedBox(width: 6),
                            InkWell(
                              customBorder: const CircleBorder(),
                              onTap: () => session.endCall(),
                              child: const CircleAvatar(
                                radius: 17,
                                backgroundColor: Color(0xFFC0392B),
                                child: Icon(
                                  Icons.call_end,
                                  color: Colors.white,
                                  size: 17,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class CallScreen extends StatefulWidget {
  final CallSession session;

  const CallScreen({super.key, required this.session});

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  CallSession get session => widget.session;
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    session.screenVisible = true;
    session.addListener(_onSessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      session.refresh();
    });
  }

  void _onSessionChanged() {
    if (!mounted) return;
    if (session.finished && !_popped) {
      _popped = true;
      if (Navigator.canPop(context)) {
        Navigator.pop(context);
      }
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    session.removeListener(_onSessionChanged);
    session.screenVisible = false;
    // Leaving this screen minimises the call; it does not end it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!session.finished) session.refresh();
    });
    super.dispose();
  }

  Widget _controlButton({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    Color background = const Color(0xFF123B35),
    Color foreground = Colors.white,
    double size = 58,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: background,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onPressed,
            child: SizedBox(
              width: size,
              height: size,
              child: Icon(icon, color: foreground, size: size * 0.42),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(label,
            style: const TextStyle(color: Colors.white70, fontSize: 11)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final incoming = !session.isCaller && !session.accepted;
    final showRemoteVideo = session.video &&
        session.accepted &&
        session.remoteRenderer.srcObject != null;
    return Scaffold(
      backgroundColor: navy,
      body: SafeArea(
        child: Stack(
          children: [
            if (showRemoteVideo)
              Positioned.fill(
                child: RTCVideoView(
                  session.remoteRenderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                ),
              ),
            if (!showRemoteVideo)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: blue, width: 2.5),
                      ),
                      child: InitialAvatar(
                        name: session.otherName,
                        radius: 52,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      session.otherName,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 26,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(session.statusText,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 15)),
                  ],
                ),
              ),
            if (showRemoteVideo)
              Positioned(
                top: 16,
                left: 20,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(session.otherName,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.w700)),
                    Text(session.statusText,
                        style: const TextStyle(color: Colors.white70)),
                  ],
                ),
              ),
            if (!incoming)
              Positioned(
                top: 8,
                left: 8,
                child: IconButton(
                  tooltip: tr('ছোট করুন', 'Minimise'),
                  icon: const Icon(
                    Icons.keyboard_arrow_down,
                    color: Colors.white,
                    size: 30,
                  ),
                  onPressed: () => Navigator.pop(context),
                ),
              ),
            if (session.video && session.accepted && session.cameraOn)
              Positioned(
                top: 16,
                right: 16,
                width: 104,
                height: 148,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: RTCVideoView(
                    session.localRenderer,
                    mirror: true,
                    objectFit:
                        RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                  ),
                ),
              ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 34,
              child: incoming
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _controlButton(
                          icon: Icons.call_end,
                          label: tr('কাটুন', 'Decline'),
                          background: const Color(0xFFC0392B),
                          size: 68,
                          onPressed: () => session.decline(),
                        ),
                        _controlButton(
                          icon:
                              session.video ? Icons.videocam : Icons.call,
                          label: tr('ধরুন', 'Accept'),
                          background: blue,
                          size: 68,
                          onPressed: () => session.accept(),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _controlButton(
                          icon:
                              session.muted ? Icons.mic_off : Icons.mic,
                          label: session.muted
                              ? tr('আনমিউট', 'Unmute')
                              : tr('মিউট', 'Mute'),
                          background: session.muted
                              ? Colors.white
                              : const Color(0xFF123B35),
                          foreground: session.muted ? navy : Colors.white,
                          onPressed: session.toggleMute,
                        ),
                        _controlButton(
                          icon: session.speakerOn
                              ? Icons.volume_up
                              : Icons.hearing,
                          label: tr('স্পিকার', 'Speaker'),
                          background: session.speakerOn
                              ? Colors.white
                              : const Color(0xFF123B35),
                          foreground:
                              session.speakerOn ? navy : Colors.white,
                          onPressed: () => session.toggleSpeaker(),
                        ),
                        if (session.video)
                          _controlButton(
                            icon: session.cameraOn
                                ? Icons.videocam
                                : Icons.videocam_off,
                            label: tr('ক্যামেরা', 'Camera'),
                            background: session.cameraOn
                                ? const Color(0xFF123B35)
                                : Colors.white,
                            foreground:
                                session.cameraOn ? Colors.white : navy,
                            onPressed: session.toggleCamera,
                          ),
                        if (session.video)
                          _controlButton(
                            icon: Icons.cameraswitch_outlined,
                            label: tr('ঘোরান', 'Flip'),
                            onPressed: () => session.flipCamera(),
                          ),
                        _controlButton(
                          icon: Icons.call_end,
                          label: tr('শেষ করুন', 'End'),
                          background: const Color(0xFFC0392B),
                          size: 68,
                          onPressed: () => session.endCall(),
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

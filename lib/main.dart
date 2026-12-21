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
import 'package:image_picker/image_picker.dart';

/// DUET design system — bright and clean like WhatsApp/Messenger:
/// white and very light surfaces, vivid tiya (parrot teal-green) as
/// the hero colour for headers, buttons, selected states and own
/// message bubbles, crisp dark text. Full-HD colour, never dull.
const navy = Color(0xFF075E54); // deep teal (call screen / accents)
const blue = Color(0xFF008069); // tiya deep (headers, own bubble)
const tiyaBright = Color(0xFF00A884); // tiya vivid (buttons, icons)
const tiyaSoft = Color(0xFF128C7E); // tiya mid (small accent text)
const pale = Color(0xFFE7F6F0); // light tiya tint (chips, selected)
const inkSoft = Color(0xFF667781); // secondary text
const surfaceWarm = Color(0xFFF0F2F5); // app background (light)
const inkSurface = Color(0xFFFFFFFF); // cards / bars / inputs
const inkSurface2 = Color(0xFFFFFFFF); // other bubble / dialogs
const lineSoft = Color(0xFFE9EDEF); // hairlines
const textHi = Color(0xFF111B21); // primary text
const danger = Color(0xFFE53935);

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
  'duet_calls_v2',
  'DUET Calls',
  description: 'Incoming DUET calls',
  importance: Importance.max,
  playSound: true,
  // The phone's own ringtone, never a custom sound.
  sound: UriAndroidNotificationSound(
      'content://settings/system/ringtone'),
  enableVibration: true,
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

/// Last call-push / call-send outcome, shown in Profile > Call alerts
/// so a failed closed-app call can be diagnosed on the phone itself
/// instead of guessing. Written from the FCM background isolate too.
Future<void> recordCallDiagnostic(String key, String value) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        key, '${DateTime.now().toIso8601String()}|$value');
  } catch (_) {}
}

/// Small platform bridge (patched into MainActivity by CI) for the
/// system settings a calling app needs: battery-optimisation
/// exemption (Samsung/Xiaomi sleep kills data-only call pushes) and
/// the app-settings page. Every call is safe if the channel is absent.
class SystemSettings {
  static const _channel = MethodChannel('duet/system');

  static Future<bool> isBatteryUnrestricted() async {
    try {
      return await _channel
              .invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> requestBatteryUnrestricted() async {
    try {
      await _channel.invokeMethod('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }

  static Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod('openAppSettings');
    } catch (_) {}
  }

  static Future<bool> notificationsEnabled() async {
    try {
      final plugin = localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      return await plugin?.areNotificationsEnabled() ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> requestNotifications() async {
    try {
      final plugin = localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await plugin?.requestNotificationsPermission();
    } catch (_) {}
  }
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
  // Keep this path as short as possible: Android gives a data-only
  // FCM wake-up only a few seconds, and Samsung/Xiaomi battery
  // managers are stricter still. Ringing must be the FIRST real
  // work — every network check happens after the call screen is up
  // (see handleIncomingCallData). Nothing here may throw.
  if (!isCallData(message.data)) return;
  unawaited(recordCallDiagnostic(
      'duet_last_call_push', 'received ${message.data['callId']}'));
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  try {
    await loadLanguage();
  } catch (_) {}
  try {
    await handleIncomingCallData(message.data);
  } catch (e) {
    unawaited(recordCallDiagnostic(
        'duet_last_call_push', 'handler error: $e'));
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
      backgroundColor: '#075E54',
      actionColor: '#25D366',
      textColor: '#ffffff',
      incomingCallNotificationChannelName: 'Incoming Call',
      missedCallNotificationChannelName: 'Missed Call',
      isShowCallID: false,
      isShowFullLockedScreen: true,
    ),
  );
  await FlutterCallkitIncoming.showCallkitIncoming(params);
}

/// True only when another call is *provably* live on this phone.
/// The old version treated an unverifiable stale native call as
/// "busy" forever in the background isolate (Firestore read failing
/// there silently rejected every new closed-app call). Now: a live
/// main-isolate session or a Firestore-verified ringing/accepted
/// other call means busy; anything unverifiable is cleaned up and
/// never blocks ringing.
Future<bool> isBusyWithOtherCall(String callId) async {
  final session = CallManager.instance.active.value;
  if (session != null && !session.finished) {
    return session.callId != callId;
  }
  try {
    final calls = await FlutterCallkitIncoming.activeCalls()
        .timeout(const Duration(seconds: 2), onTimeout: () => []);
    for (final call in calls) {
      if (call.id.isEmpty || call.id == callId) continue;
      try {
        final snap = await db
            .collection('calls')
            .doc(call.id)
            .get()
            .timeout(const Duration(seconds: 2));
        final data = snap.data();
        final status = data?['status']?.toString();
        final created = data?['createdAt'] as Timestamp?;
        final freshRing = status == 'ringing' &&
            created != null &&
            DateTime.now().difference(created.toDate()) <
                const Duration(seconds: 90);
        if (status == 'accepted' || freshRing) return true;
        await FlutterCallkitIncoming.endCall(call.id);
      } catch (_) {
        // Cannot verify (offline / auth not restored): a leftover
        // native entry must not silence a real incoming call.
        try {
          await FlutterCallkitIncoming.endCall(call.id);
        } catch (_) {}
      }
    }
  } catch (e) {
    debugPrint('Active call check failed: $e');
  }
  return false;
}

/// Entry point for an incoming call from FCM data (or the in-app
/// Firestore listener). RING FIRST, verify after: the native call
/// screen goes up immediately from the push details alone, because
/// the FCM background isolate may be killed within seconds — the
/// old order (busy check + Firestore lookup + permission check,
/// up to ~13s of sequential timeouts, *then* ring) lost closed-app
/// calls before the screen ever appeared. Verification runs after
/// ringing and only tears the screen down if the call is provably
/// over or this phone is provably busy with another live call.
Future<void> handleIncomingCallData(Map<String, dynamic> data) async {
  final callId = data['callId']?.toString() ?? '';
  if (callId.isEmpty) return;
  if (handledIncomingCallIds.contains(callId)) return;
  handledIncomingCallIds.add(callId);

  var callerId = data['senderId']?.toString() ??
      data['callerId']?.toString() ??
      '';
  var callerName = data['callerName']?.toString() ?? '';
  var callType = data['callType']?.toString() ?? '';
  if (callerName.isEmpty) callerName = 'DUET User';
  final video = callType == 'video';

  // Already accepting/accepted in this isolate: a second ring for
  // the same call (Firestore listener racing the push, or the push
  // racing the accept tap) must not disturb the connecting call.
  final existing = CallManager.instance.active.value;
  if (existing != null &&
      existing.callId == callId &&
      (existing.accepting || existing.accepted)) {
    return;
  }

  // A live session in this isolate is the one case where ringing a
  // second call is definitely wrong — reject as busy right away.
  final live = CallManager.instance.active.value;
  if (live != null && !live.finished && live.callId != callId) {
    unawaited(recordCallDiagnostic(
        'duet_last_call_push', 'busy-rejected $callId'));
    try {
      await db
          .collection('calls')
          .doc(callId)
          .update({'status': 'rejected', 'busy': true});
    } catch (_) {}
    return;
  }

  CallManager.instance.prepareIncoming(
    callId: callId,
    callerId: callerId,
    callerName: callerName,
    video: video,
  );

  // Main isolate only: if the native call screen is already up for
  // this call (the FCM background isolate rang it before the app
  // launched), do not show it again — re-showing resets the native
  // call UI right as the user taps Accept and can strand the call
  // on "Connecting…". Just acknowledge ringing and keep the session.
  if (navigatorKey.currentContext != null) {
    try {
      final native = await FlutterCallkitIncoming.activeCalls()
          .timeout(const Duration(seconds: 2), onTimeout: () => []);
      if (native.any((c) => c.id == callId)) {
        unawaited(
          db.collection('calls').doc(callId).update({
            'calleeRinging': true,
            'ringingAt': FieldValue.serverTimestamp(),
          }).catchError((Object e) {}),
        );
        return;
      }
    } catch (_) {}
  }

  // 1) Ring now.
  var shown = false;
  var canFullScreen = true;
  try {
    canFullScreen = await FlutterCallkitIncoming.canUseFullScreenIntent()
        .timeout(const Duration(seconds: 2), onTimeout: () => true);
  } catch (_) {}
  try {
    await showIncomingCallKit(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      video: video,
    );
    shown = canFullScreen;
    unawaited(recordCallDiagnostic('duet_last_call_push',
        'ringing shown=$shown fullScreen=$canFullScreen $callId'));
  } catch (e) {
    debugPrint('showCallkitIncoming failed: $e');
    unawaited(recordCallDiagnostic(
        'duet_last_call_push', 'callkit failed: $e'));
  }
  if (!shown) {
    // No full-screen permission (or callkit failed): a
    // full-screen-intent notification with the phone's ringtone so
    // the call still appears outside the app; tapping it opens
    // DUET straight into the incoming-call flow.
    await showIncomingCallFallback(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      video: video,
    );
  }

  // 2) Verify after ringing; only a provably-dead call or a provably
  // live other call takes the screen down again.
  unawaited(() async {
    try {
      if (await isBusyWithOtherCall(callId)) {
        await FlutterCallkitIncoming.endCall(callId);
        handledIncomingCallIds.remove(callId);
        try {
          await db
              .collection('calls')
              .doc(callId)
              .update({'status': 'rejected', 'busy': true});
        } catch (_) {}
        return;
      }
      final snap = await db
          .collection('calls')
          .doc(callId)
          .get()
          .timeout(const Duration(seconds: 5));
      final doc = snap.data();
      if (doc != null && doc['status']?.toString() != 'ringing') {
        // Caller already hung up: stop ringing for a dead call.
        final session = CallManager.instance.active.value;
        if (session != null &&
            session.callId == callId &&
            !session.accepted) {
          session.finish(fromCallkit: true);
        } else {
          await FlutterCallkitIncoming.endCall(callId);
        }
        handledIncomingCallIds.remove(callId);
      }
    } catch (e) {
      // Verification failed (offline / auth not restored in the
      // background isolate): keep ringing from the push details.
      debugPrint('Incoming call verify failed: $e');
    }
  }());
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
          sound: const UriAndroidNotificationSound(
              'content://settings/system/ringtone'),
          playSound: true,
          enableVibration: true,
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

/// Presence is accurate only if it goes stale when the app dies:
/// online=true plus a 30s heartbeat refreshing lastSeen; readers
/// treat lastSeen older than 75s as offline even if the flag was
/// left true by a killed process.
bool isOnlineNow(Map<String, dynamic>? user) {
  if (user == null || user['online'] != true) return false;
  final seen = user['lastSeen'] as Timestamp?;
  if (seen == null) return false;
  return DateTime.now().difference(seen.toDate()) <
      const Duration(seconds: 75);
}

bool isTypingIn(Map<String, dynamic>? user, String chatId) {
  if (user == null || user['typingIn']?.toString() != chatId) {
    return false;
  }
  final at = user['typingAt'] as Timestamp?;
  if (at == null) return false;
  return DateTime.now().difference(at.toDate()) <
      const Duration(seconds: 6);
}

String formatLastSeen(Map<String, dynamic>? user) {
  final seen = user?['lastSeen'] as Timestamp?;
  if (seen == null) return tr('অফলাইন', 'Offline');
  final date = seen.toDate();
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(date.year, date.month, date.day);
  final time = formatTime(seen);
  if (day == today) return tr('শেষ দেখা আজ $time', 'Last seen today at $time');
  if (today.difference(day).inDays == 1) {
    return tr('শেষ দেখা গতকাল $time', 'Last seen yesterday at $time');
  }
  return tr('শেষ দেখা ${date.day}/${date.month}/${date.year}',
      'Last seen ${date.day}/${date.month}/${date.year}');
}

/// Writes my own presence. Called on launch/resume (online +
/// heartbeat) and on pause/logout (offline immediately).
class Presence {
  Presence._();
  static Timer? _heartbeat;

  static Future<void> _write(bool online) async {
    final uid = auth.currentUser?.uid;
    if (uid == null) return;
    try {
      await db.collection('users').doc(uid).set({
        'online': online,
        'lastSeen': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('Presence write failed: $e');
    }
  }

  static void goOnline() {
    unawaited(_write(true));
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(_write(true));
    });
  }

  static Future<void> goOffline() async {
    _heartbeat?.cancel();
    _heartbeat = null;
    await _write(false);
  }
}

String formatDuration(int totalSeconds) {
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Avatar with the person's initial on a bright colourful disc,
/// like WhatsApp/Messenger contact avatars.
class InitialAvatar extends StatelessWidget {
  final String name;
  final double radius;

  const InitialAvatar({super.key, required this.name, this.radius = 22});

  static const tones = <Color>[
    Color(0xFF00A884),
    Color(0xFF128C7E),
    Color(0xFF2AABEE),
    Color(0xFF7C4DFF),
    Color(0xFFFF8A00),
    Color(0xFFEC407A),
    Color(0xFF06CF9C),
    Color(0xFF5B8DEF),
  ];

  @override
  Widget build(BuildContext context) {
    final trimmed = name.trim();
    final initial =
        trimmed.isEmpty ? 'D' : trimmed.characters.first.toUpperCase();
    final tone = tones[trimmed.hashCode.abs() % tones.length];

    return Container(
      width: radius * 2,
      height: radius * 2,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: tone,
      ),
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          color: Colors.white,
          fontSize: radius * 0.78,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// Avatar that shows the profile photo when one is set, otherwise
/// the colourful initial disc. Photo is stored compressed base64
/// in users/{uid}.photoBase64 (no Firebase Storage / Blaze needed).
class UserAvatar extends StatelessWidget {
  final String name;
  final String? photoBase64;
  final double radius;
  final bool online;

  const UserAvatar({
    super.key,
    required this.name,
    this.photoBase64,
    this.radius = 22,
    this.online = false,
  });

  static final Map<String, Uint8List> _cache = {};

  static Uint8List? decode(String? value) {
    if (value == null || value.isEmpty) return null;
    final cached = _cache[value];
    if (cached != null) return cached;
    try {
      final bytes = base64Decode(value);
      if (_cache.length > 40) _cache.clear();
      _cache[value] = bytes;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = decode(photoBase64);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        if (bytes != null)
          CircleAvatar(
            radius: radius,
            backgroundImage: MemoryImage(bytes),
          )
        else
          InitialAvatar(name: name, radius: radius),
        if (online)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: radius * 0.52,
              height: radius * 0.52,
              decoration: BoxDecoration(
                color: const Color(0xFF25D366),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2),
              ),
            ),
          ),
      ],
    );
  }
}

/// The DUET mark: a tiya disc with a soft inner glow ring.
class DuetMark extends StatelessWidget {
  final double size;
  const DuetMark({super.key, this.size = 88});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [tiyaBright, blue],
        ),
        boxShadow: [
          BoxShadow(
            color: tiyaBright.withValues(alpha: 0.35),
            blurRadius: 32,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Icon(Icons.chat_bubble_rounded,
          size: size * 0.44, color: Colors.white),
    );
  }
}

/// Shared section heading used across tabs.
class SectionTitle extends StatelessWidget {
  final String title;
  final String? subtitle;
  const SectionTitle({super.key, required this.title, this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: const TextStyle(
                fontSize: 27,
                fontWeight: FontWeight.w800,
                color: textHi,
                letterSpacing: -0.4)),
        if (subtitle != null) ...[
          const SizedBox(height: 4),
          Text(subtitle!,
              style: const TextStyle(color: inkSoft, fontSize: 13.5)),
        ],
      ],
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
            brightness: Brightness.light,
            colorScheme: const ColorScheme.light(
              primary: tiyaBright,
              onPrimary: Colors.white,
              secondary: blue,
              surface: inkSurface,
              onSurface: textHi,
              error: danger,
            ),
            scaffoldBackgroundColor: surfaceWarm,
            appBarTheme: const AppBarTheme(
              backgroundColor: blue,
              foregroundColor: Colors.white,
              elevation: 0,
              scrolledUnderElevation: 0,
              surfaceTintColor: Colors.transparent,
              titleTextStyle: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700),
            ),
            cardTheme: CardThemeData(
              color: inkSurface,
              elevation: 0,
              margin: EdgeInsets.zero,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: const BorderSide(color: lineSoft),
              ),
            ),
            textTheme: const TextTheme(
              titleLarge: TextStyle(
                  color: textHi, fontWeight: FontWeight.w800),
              titleMedium: TextStyle(
                  color: textHi, fontWeight: FontWeight.w700),
              bodyLarge: TextStyle(color: textHi, height: 1.4),
              bodyMedium: TextStyle(color: textHi, height: 1.4),
              bodySmall: TextStyle(color: inkSoft, height: 1.35),
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                backgroundColor: tiyaBright,
                foregroundColor: Colors.white,
                textStyle: const TextStyle(
                    fontSize: 15.5, fontWeight: FontWeight.w700),
                padding: const EdgeInsets.symmetric(
                    horizontal: 22, vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
            textButtonTheme: TextButtonThemeData(
              style: TextButton.styleFrom(foregroundColor: blue),
            ),
            iconButtonTheme: IconButtonThemeData(
              style: IconButton.styleFrom(),
            ),
            inputDecorationTheme: InputDecorationTheme(
              filled: true,
              fillColor: inkSurface,
              hintStyle: const TextStyle(color: inkSoft),
              prefixIconColor: inkSoft,
              contentPadding: const EdgeInsets.symmetric(
                  horizontal: 18, vertical: 15),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: const BorderSide(color: lineSoft),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: const BorderSide(color: lineSoft),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide:
                    const BorderSide(color: tiyaBright, width: 1.4),
              ),
            ),
            listTileTheme: const ListTileThemeData(
              contentPadding:
                  EdgeInsets.symmetric(horizontal: 18, vertical: 4),
              titleTextStyle: TextStyle(
                  color: textHi,
                  fontSize: 16,
                  fontWeight: FontWeight.w600),
              subtitleTextStyle:
                  TextStyle(color: inkSoft, fontSize: 13),
              iconColor: blue,
            ),
            dividerTheme: const DividerThemeData(color: lineSoft),
            dialogTheme: DialogThemeData(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24)),
              titleTextStyle: const TextStyle(
                  color: textHi,
                  fontSize: 19,
                  fontWeight: FontWeight.w700),
              contentTextStyle:
                  const TextStyle(color: inkSoft, height: 1.45),
            ),
            bottomSheetTheme: const BottomSheetThemeData(
              backgroundColor: inkSurface,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius:
                    BorderRadius.vertical(top: Radius.circular(28)),
              ),
            ),
            pageTransitionsTheme: PageTransitionsTheme(
              builders: {
                TargetPlatform.android:
                    FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
              },
            ),
            snackBarTheme: SnackBarThemeData(
              backgroundColor: const Color(0xFF1F2C34),
              contentTextStyle: const TextStyle(color: Colors.white),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: const BorderSide(color: lineSoft),
              ),
            ),
            progressIndicatorTheme: const ProgressIndicatorThemeData(
                color: tiyaBright),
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
        style: const TextStyle(color: textHi, fontSize: 15.5),
        decoration: InputDecoration(
          prefixIcon: Icon(icon, size: 20),
          hintText: hint,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          // Soft tiya glow behind the mark — the one decorative
          // flourish, kept quiet and premium.
          Positioned(
            top: -120,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                width: 340,
                height: 340,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      tiyaBright.withValues(alpha: 0.22),
                      tiyaBright.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(26, 24, 26, 24),
                child: Column(
                  children: [
                    const DuetMark(size: 92),
                    const SizedBox(height: 20),
                    const Text(
                      'DUET',
                      style: TextStyle(
                        color: textHi,
                        fontSize: 34,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 6,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tr('কথা হোক মন খুলে', 'Talk freely, from the heart'),
                      style: const TextStyle(
                          color: blue,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      registering
                          ? tr('নতুন অ্যাকাউন্ট খুলুন',
                              'Create your account')
                          : tr('আবার স্বাগতম', 'Welcome back'),
                      style: const TextStyle(color: inkSoft),
                    ),
                    const SizedBox(height: 30),
                    if (registering)
                      buildField(
                        nameController,
                        tr('আপনার নাম', 'Your name'),
                        Icons.person_outline_rounded,
                      ),
                    buildField(
                      phoneController,
                      tr('মোবাইল নম্বর', 'Mobile number'),
                      Icons.phone_outlined,
                      keyboard: TextInputType.phone,
                    ),
                    buildField(
                      passwordController,
                      tr('পাসওয়ার্ড', 'Password'),
                      Icons.lock_outline_rounded,
                      obscure: hidePassword,
                    ),
                    if (registering)
                      buildField(
                        confirmController,
                        tr('পাসওয়ার্ড আবার লিখুন', 'Confirm password'),
                        Icons.lock_outline_rounded,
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
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18),
                          ),
                          textStyle: const TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        onPressed: loading ? null : submit,
                        child: loading
                            ? const SizedBox(
                                height: 22,
                                width: 22,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 2.4,
                                ),
                              )
                            : Text(
                                registering
                                    ? tr('রেজিস্ট্রেশন', 'Register')
                                    : tr('লগইন', 'Login'),
                              ),
                      ),
                    ),
                    const SizedBox(height: 14),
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
                    const SizedBox(height: 12),
                    Text(
                      tr('বাংলাদেশ থেকে তৈরি • OTP ছাড়াই',
                          'Made in Bangladesh • No OTP needed'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: inkSoft,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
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
    Presence.goOnline();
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
      Presence.goOnline();
      unawaited(CallManager.instance.reconcileStaleCalls());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(Presence.goOffline());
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

  /// Closed-app calls need three things: notification permission,
  /// full-screen-intent permission (Android 14+) and battery
  /// exemption (Samsung/Xiaomi sleep otherwise blocks the data-only
  /// call push). Ask on every launch until all three are granted —
  /// the old "ask once, never again" left calls silently broken.
  Future<void> _checkFullScreenPermission() async {
    try {
      final canFullScreen =
          await FlutterCallkitIncoming.canUseFullScreenIntent();
      final notifications = await SystemSettings.notificationsEnabled();
      final battery = await SystemSettings.isBatteryUnrestricted();
      if (!mounted) return;
      if (canFullScreen && notifications && battery) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          icon: const Icon(Icons.call_rounded,
              color: tiyaBright, size: 34),
          title: Text(tr('কল যেন মিস না হয়', 'Never miss a call')),
          content: Text(tr(
            'অ্যাপ বন্ধ থাকলেও কল আসতে তিনটি অনুমতি লাগবে:\n\n'
            '১. নোটিফিকেশন অনুমতি\n'
            '২. "Full-screen notifications" অনুমতি\n'
            '৩. ব্যাটারি: DUET-এর জন্য "Unrestricted"\n\n'
            'প্রোফাইল → Call alerts থেকে একে একে ঠিক করুন।',
            'For calls to arrive when the app is closed, DUET needs:\n\n'
            '1. Notification permission\n'
            '2. "Full-screen notifications" permission\n'
            '3. Battery set to "Unrestricted" for DUET\n\n'
            'Fix them one by one in Profile → Call alerts.',
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('পরে', 'Later')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('ঠিক করুন', 'Fix now')),
            ),
          ],
        ),
      );
      if (go == true && mounted) {
        setState(() => selectedTab = 2);
      }
    } catch (e) {
      debugPrint('Call permission check failed: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    incomingCallSub?.cancel();
    unawaited(Presence.goOffline());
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
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [blue, tiyaBright],
                ),
              ),
              child: Row(
                children: [
                  const DuetMark(size: 36),
                  const SizedBox(width: 11),
                  const Text(
                    'DUET',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 21,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 3.5,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: const BoxDecoration(
                              color: Color(0xFF25D366),
                              shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 6),
                        Text(tr('অনলাইন', 'Online'),
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Container(
              width: double.infinity,
              color: blue,
              child: Row(
                children: [
                  _topTab(0, Icons.chat_bubble_rounded,
                      tr('চ্যাট', 'Chats')),
                  _topTab(1, Icons.people_alt_rounded,
                      tr('কন্টাক্ট', 'Contacts')),
                  _topTab(2, Icons.person_rounded,
                      tr('প্রোফাইল', 'Profile')),
                ],
              ),
            ),
            const NetworkStatusBar(),
            Expanded(
              child: IndexedStack(index: selectedTab, children: pages),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topTab(int index, IconData icon, String label) {
    final selected = selectedTab == index;
    return Expanded(
      child: InkWell(
        onTap: () => setState(() => selectedTab = index),
        child: Container(
          padding: const EdgeInsets.only(top: 10, bottom: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? Colors.white : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon,
                  size: 19,
                  color: selected
                      ? Colors.white
                      : Colors.white.withValues(alpha: 0.65)),
              const SizedBox(width: 6),
              Text(label,
                  style: TextStyle(
                      color: selected
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.65),
                      fontSize: 13.5,
                      fontWeight:
                          selected ? FontWeight.w800 : FontWeight.w600)),
            ],
          ),
        ),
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
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 2),
          decoration: BoxDecoration(
            color: const Color(0xFFFFF3CD),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFFFE08A)),
          ),
          padding: const EdgeInsets.symmetric(
            vertical: 7,
            horizontal: 12,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.wifi_off_rounded, size: 16, color: Color(0xFF8A6D00)),
              const SizedBox(width: 7),
              Text(
                tr(
                  'অফলাইন — সংযোগ ফিরে এলে সিঙ্ক হবে',
                  'Offline — changes will sync when connected',
                ),
                style: const TextStyle(
                    fontSize: 12, color: Color(0xFF8A6D00)),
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
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
          child: SectionTitle(
            title: tr('আপনার মেসেজ', 'Your messages'),
            subtitle:
                tr('DUET-এর সঙ্গে যুক্ত থাকুন।', 'Stay connected with DUET.'),
          ),
        ),
        const SizedBox(height: 12),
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
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: pale,
                            shape: BoxShape.circle,
                            border: Border.all(color: lineSoft),
                          ),
                          child: const Icon(Icons.chat_bubble_rounded,
                              size: 34, color: tiyaBright),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          tr('এখনো কোনো চ্যাট নেই', 'No chats yet'),
                          style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: textHi),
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

                  final chatId = docs[index].id;
                  return StreamBuilder<
                      DocumentSnapshot<Map<String, dynamic>>>(
                    stream:
                        db.collection('users').doc(otherUid).snapshots(),
                    builder: (context, userSnapshot) {
                      final user = userSnapshot.data?.data();
                      final name = user?['name']?.toString() ?? 'DUET User';
                      final online = isOnlineNow(user);
                      final typing = isTypingIn(user, chatId);
                      return StreamBuilder<
                          QuerySnapshot<Map<String, dynamic>>>(
                        stream: db
                            .collection('chats')
                            .doc(chatId)
                            .collection('messages')
                            .orderBy('createdAt')
                            .snapshots(),
                        builder: (context, msgSnapshot) {
                          final msgs = msgSnapshot.data?.docs ?? [];
                          var unread = 0;
                          final undelivered = <DocumentReference<
                              Map<String, dynamic>>>[];
                          for (final doc in msgs) {
                            final d = doc.data();
                            if (d['senderId'] == uid) continue;
                            if (d['deletedForEveryone'] == true) continue;
                            final deletedFor =
                                List<String>.from(d['deletedFor'] ?? []);
                            if (deletedFor.contains(uid)) continue;
                            final readBy =
                                List<String>.from(d['readBy'] ?? []);
                            if (!readBy.contains(uid)) unread++;
                            final delivered =
                                List<String>.from(d['deliveredTo'] ?? []);
                            if (!delivered.contains(uid)) {
                              undelivered.add(doc.reference);
                            }
                          }
                          if (undelivered.isNotEmpty) {
                            // Recipient app is open: mark delivered so
                            // the sender's tick turns double exactly.
                            WidgetsBinding.instance
                                .addPostFrameCallback((_) async {
                              try {
                                final batch = db.batch();
                                for (final ref in undelivered.take(400)) {
                                  batch.update(ref, {
                                    'deliveredTo':
                                        FieldValue.arrayUnion([uid]),
                                  });
                                }
                                await batch.commit();
                              } catch (_) {}
                            });
                          }
                          Map<String, dynamic>? last;
                          if (msgs.isNotEmpty) last = msgs.last.data();
                          final lastMine = last?['senderId'] == uid;
                          final lastSeenTick = lastMine &&
                              List<String>.from(last?['readBy'] ?? [])
                                  .contains(otherUid);
                          final lastDelivered = lastMine &&
                              List<String>.from(
                                      last?['deliveredTo'] ?? [])
                                  .contains(otherUid);
                          final subtitle = typing
                              ? tr('টাইপ করছে…', 'typing…')
                              : online
                                  ? tr('অনলাইন', 'Online')
                                  : (chat['lastMessage']?.toString() ??
                                      tr('চ্যাট শুরু করুন',
                                          'Start chatting'));
                          return RepaintBoundary(
                            child: Container(
                              margin: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: inkSurface,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(color: lineSoft),
                              ),
                              child: ListTile(
                                contentPadding:
                                    const EdgeInsets.symmetric(
                                        horizontal: 14, vertical: 5),
                                leading: UserAvatar(
                                  name: name,
                                  photoBase64:
                                      user?['photoBase64']?.toString(),
                                  radius: 25,
                                  online: online,
                                ),
                                title: Text(
                                  name,
                                  style: TextStyle(
                                    color: textHi,
                                    fontWeight: unread > 0
                                        ? FontWeight.w800
                                        : FontWeight.w700,
                                    fontSize: 16,
                                  ),
                                ),
                                subtitle: Row(
                                  children: [
                                    if (lastMine && !typing) ...[
                                      Icon(
                                        lastDelivered || lastSeenTick
                                            ? Icons.done_all
                                            : Icons.check,
                                        size: 15,
                                        color: lastSeenTick
                                            ? const Color(0xFF53BDEB)
                                            : inkSoft,
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    Expanded(
                                      child: Text(
                                        subtitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                            color: typing || online
                                                ? blue
                                                : inkSoft,
                                            fontSize: 13,
                                            fontWeight: typing ||
                                                    unread > 0
                                                ? FontWeight.w700
                                                : FontWeight.w400),
                                      ),
                                    ),
                                  ],
                                ),
                                trailing: Column(
                                  mainAxisAlignment:
                                      MainAxisAlignment.center,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.end,
                                  children: [
                                    Text(
                                      formatTime(chat['updatedAt']
                                          as Timestamp?),
                                      style: TextStyle(
                                          color:
                                              unread > 0 ? blue : inkSoft,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600),
                                    ),
                                    const SizedBox(height: 4),
                                    if (unread > 0)
                                      Container(
                                        padding:
                                            const EdgeInsets.symmetric(
                                                horizontal: 7,
                                                vertical: 2),
                                        decoration: const BoxDecoration(
                                          color: Color(0xFF25D366),
                                          shape: BoxShape.circle,
                                        ),
                                        child: Text(
                                          unread > 99
                                              ? '99+'
                                              : '$unread',
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 11,
                                              fontWeight:
                                                  FontWeight.w800),
                                        ),
                                      )
                                    else
                                      const SizedBox(height: 16),
                                  ],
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
                                            leading: const Icon(Icons.chat_bubble_rounded, color: tiyaBright),
                                            title: Text(tr('চ্যাট খুলুন', 'Open chat')),
                                            onTap: () {
                                              Navigator.pop(sheetContext);
                                              openChatRoom(context, otherUid, name);
                                            },
                                          ),
                                          ListTile(
                                            leading: const Icon(Icons.call_rounded, color: tiyaBright),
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
                                            leading: const Icon(Icons.videocam_rounded, color: tiyaBright),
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
          SectionTitle(
            title: tr('মানুষ খুঁজুন', 'Find people'),
            subtitle: tr('মোবাইল নম্বর দিয়ে DUET অ্যাকাউন্ট খুঁজুন।',
                'Find a DUET account by mobile number.'),
          ),
          const SizedBox(height: 18),
          TextField(
            controller: phoneController,
            keyboardType: TextInputType.phone,
            style: const TextStyle(color: textHi, fontSize: 15.5),
            decoration: InputDecoration(
              hintText: tr('মোবাইল নম্বর লিখুন', 'Enter mobile number'),
              prefixIcon: const Icon(Icons.phone_outlined, size: 20),
              suffixIcon: Padding(
                padding: const EdgeInsets.all(5),
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: searching ? null : searchUser,
                  child: const Icon(Icons.search_rounded, size: 19),
                ),
              ),
            ),
            onSubmitted: (_) => searchUser(),
          ),
          const SizedBox(height: 15),
          if (searching) const LinearProgressIndicator(),
          if (errorText != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFFFE8E8),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFFFC9C9)),
              ),
              child: Text(
                errorText!,
                style: const TextStyle(color: Color(0xFFB3261E)),
              ),
            ),
          if (foundUser != null)
            Card(
              child: ListTile(
                leading: UserAvatar(
                  name: foundUser!['name']?.toString() ?? 'DUET User',
                  photoBase64: foundUser!['photoBase64']?.toString(),
                  online: isOnlineNow(foundUser),
                ),
                title: Text(foundUser!['name'] ?? 'DUET User'),
                subtitle: Text(foundUser!['phone'] ?? ''),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: tr('অডিও কল', 'Audio call'),
                      icon: const Icon(Icons.call_rounded, color: tiyaBright),
                      onPressed: () => startOutgoingCall(context,
                          otherUid: foundUser!['uid'],
                          otherName: foundUser!['name'] ?? 'DUET User',
                          video: false),
                    ),
                    IconButton(
                      tooltip: tr('ভিডিও কল', 'Video call'),
                      icon: const Icon(Icons.videocam_rounded, color: tiyaBright),
                      onPressed: () => startOutgoingCall(context,
                          otherUid: foundUser!['uid'],
                          otherName: foundUser!['name'] ?? 'DUET User',
                          video: true),
                    ),
                    const Icon(Icons.chat_bubble_rounded, color: tiyaBright),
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
  DateTime? _lastTypingWrite;
  bool _typingSent = false;

  /// Typing indicator lives on my own users doc (typingIn/typingAt)
  /// so no chat-doc field whitelist is involved. Throttled writes.
  void _setTyping(bool typing) {
    final now = DateTime.now();
    if (typing &&
        _typingSent &&
        _lastTypingWrite != null &&
        now.difference(_lastTypingWrite!) <
            const Duration(seconds: 3)) {
      return;
    }
    if (!typing && !_typingSent) return;
    _typingSent = typing;
    _lastTypingWrite = now;
    unawaited(
      db.collection('users').doc(uid).set({
        'typingIn': typing ? widget.chatId : '',
        'typingAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true)).catchError((Object e) {}),
    );
  }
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
    _setTyping(false);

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

    final fg = mine ? Colors.white : textHi;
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
            backgroundColor: mine ? Colors.white : tiyaBright,
            child: Icon(
              playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: mine ? blue : Colors.white,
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
      showDragHandle: true,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!deleted && text.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.copy_rounded),
                  title: Text(tr('Copy', 'Copy')),
                  onTap: () => Navigator.pop(sheetContext, 'copy'),
                ),
              if (canEdit)
                ListTile(
                  leading: const Icon(Icons.edit_rounded),
                  title: Text(tr('Edit', 'Edit')),
                  onTap: () => Navigator.pop(sheetContext, 'edit'),
                ),
              ListTile(
                leading: const Icon(Icons.check_circle_outline_rounded),
                title: Text(tr('Select', 'Select')),
                onTap: () => Navigator.pop(sheetContext, 'select'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline_rounded),
                title: Text(tr('Delete for me', 'Delete for me')),
                onTap: () => Navigator.pop(sheetContext, 'deleteMe'),
              ),
              if (mine && !deleted)
                ListTile(
                  leading: const Icon(
                    Icons.delete_forever_rounded,
                    color: danger,
                  ),
                  title: Text(
                    tr('Delete for everyone', 'Delete for everyone'),
                    style: const TextStyle(color: danger),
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
          constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.76),
          margin: const EdgeInsets.only(bottom: 7),
          padding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            gradient: mine && !selected
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [tiyaBright, blue],
                  )
                : null,
            color: selected
                ? navy
                : mine
                    ? null
                    : inkSurface2,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(20),
              topRight: const Radius.circular(20),
              bottomLeft: Radius.circular(mine ? 20 : 6),
              bottomRight: Radius.circular(mine ? 6 : 20),
            ),
            border: selected
                ? Border.all(color: tiyaBright, width: 1.5)
                : mine
                    ? null
                    : Border.all(color: lineSoft),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.07),
                blurRadius: 8,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (deleted)
                Text(
                  tr('এই মেসেজটি মুছে ফেলা হয়েছে',
                      'This message was deleted'),
                  style: TextStyle(
                    color: mine ? Colors.white70 : inkSoft,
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
                      color: mine ? Colors.white : textHi,
                      fontSize: 15.5,
                      height: 1.38,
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
                        color: mine ? Colors.white70 : inkSoft,
                        fontSize: 10,
                      ),
                    ),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    formatTime(timestamp),
                    style: TextStyle(
                      color: mine ? Colors.white70 : inkSoft,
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
                    color: Color(0xFF9BE7FF),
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
      _setTyping(nowHasText);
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
    _setTyping(false);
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
      backgroundColor: const Color(0xFFECE5DD),
      appBar: AppBar(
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
            : StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream:
                    db.collection('users').doc(widget.otherUid).snapshots(),
                builder: (context, snapshot) {
                  final user = snapshot.data?.data();
                  final name =
                      user?['name']?.toString() ?? widget.otherName;
                  final online = isOnlineNow(user);
                  final typing = isTypingIn(user, widget.chatId);
                  final subtitle = typing
                      ? tr('টাইপ করছে…', 'typing…')
                      : online
                          ? tr('অনলাইন', 'Online')
                          : formatLastSeen(user);
                  return Row(
                    children: [
                      UserAvatar(
                        name: name,
                        photoBase64: user?['photoBase64']?.toString(),
                        radius: 19,
                        online: online,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 17,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Colors.white
                                    .withValues(alpha: 0.85),
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
        actions: [
          if (selectedMessageIds.isEmpty) ...[
            IconButton(
              tooltip: tr('অডিও কল', 'Audio call'),
              icon: const Icon(Icons.call_rounded, color: Colors.white),
              onPressed: () => startOutgoingCall(context,
                  otherUid: widget.otherUid,
                  otherName: widget.otherName,
                  video: false),
            ),
            IconButton(
              tooltip: tr('ভিডিও কল', 'Video call'),
              icon: const Icon(Icons.videocam_rounded, color: Colors.white),
              onPressed: () => startOutgoingCall(context,
                  otherUid: widget.otherUid,
                  otherName: widget.otherName,
                  video: true),
            ),
          ],
          if (selectedMessageIds.isNotEmpty)
            IconButton(
              tooltip: tr('Delete for me', 'Delete for me'),
              icon: const Icon(Icons.delete_outline_rounded),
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
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        StreamBuilder<
                            DocumentSnapshot<Map<String, dynamic>>>(
                          stream: db
                              .collection('users')
                              .doc(widget.otherUid)
                              .snapshots(),
                          builder: (context, snap) => UserAvatar(
                            name: widget.otherName,
                            photoBase64: snap.data
                                ?.data()?['photoBase64']
                                ?.toString(),
                            radius: 34,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          widget.otherName,
                          style: const TextStyle(
                              color: textHi,
                              fontSize: 18,
                              fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          tr('কথোপকথন শুরু করুন',
                              'Start a conversation'),
                          style: const TextStyle(color: inkSoft),
                        ),
                      ],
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
                        color: inkSurface,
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
                              color: textHi,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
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
                            backgroundColor: tiyaBright,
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
                            style: const TextStyle(
                                color: textHi, fontSize: 15.5),
                            decoration: InputDecoration(
                              hintText: tr(
                                'মেসেজ লিখুন...',
                                'Write a message...',
                              ),
                              filled: true,
                              fillColor: inkSurface,
                              contentPadding:
                                  const EdgeInsets.symmetric(
                                horizontal: 18,
                                vertical: 13,
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(26),
                                borderSide: const BorderSide(
                                  color: lineSoft,
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(26),
                                borderSide: const BorderSide(
                                  color: tiyaBright,
                                  width: 1.3,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [tiyaBright, blue],
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: tiyaBright.withValues(alpha: 0.3),
                                blurRadius: 14,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: CircleAvatar(
                          radius: 25,
                          backgroundColor: Colors.transparent,
                          child: isUploadingVoice
                              ? const SizedBox(
                                  height: 20,
                                  width: 20,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2.4,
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

/// Live status of the three things closed-app calls need, with a
/// fix button for each, plus the last call-push / call-send result
/// recorded on this phone for diagnosis.
class CallAlertsCard extends StatefulWidget {
  const CallAlertsCard({super.key});

  @override
  State<CallAlertsCard> createState() => _CallAlertsCardState();
}

class _CallAlertsCardState extends State<CallAlertsCard>
    with WidgetsBindingObserver {
  bool? notifications;
  bool? fullScreen;
  bool? battery;
  String? lastPush;
  String? lastSent;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final n = await SystemSettings.notificationsEnabled();
    var f = true;
    try {
      f = await FlutterCallkitIncoming.canUseFullScreenIntent();
    } catch (_) {}
    final b = await SystemSettings.isBatteryUnrestricted();
    String? push;
    String? sent;
    try {
      final prefs = await SharedPreferences.getInstance();
      push = prefs.getString('duet_last_call_push');
      sent = prefs.getString('duet_last_call_sent');
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      notifications = n;
      fullScreen = f;
      battery = b;
      lastPush = push;
      lastSent = sent;
    });
  }

  String _when(String? raw) {
    if (raw == null) return tr('এখনো কোনো রেকর্ড নেই', 'No record yet');
    final parts = raw.split('|');
    final time = DateTime.tryParse(parts.first);
    final detail = parts.length > 1 ? parts.sublist(1).join('|') : '';
    final stamp = time == null
        ? ''
        : '${time.day}/${time.month} '
            '${time.hour.toString().padLeft(2, '0')}:'
            '${time.minute.toString().padLeft(2, '0')}';
    return '$stamp  $detail'.trim();
  }

  Widget _row({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool? ok,
    required VoidCallback onFix,
  }) {
    return ListTile(
      leading: Icon(icon, color: tiyaBright),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: ok == null
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2))
          : ok
              ? const Icon(Icons.check_circle_rounded,
                  color: tiyaBright, size: 26)
              : FilledButton(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 8),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: onFix,
                  child: Text(tr('ঠিক করুন', 'Fix')),
                ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Column(
        children: [
          _row(
            icon: Icons.notifications_rounded,
            title: tr('নোটিফিকেশন অনুমতি', 'Notification permission'),
            subtitle: tr('কল ও মেসেজের নোটিফিকেশনের জন্য',
                'For call and message notifications'),
            ok: notifications,
            onFix: () async {
              await SystemSettings.requestNotifications();
              await _refresh();
              if (notifications != true) {
                await SystemSettings.openAppSettings();
              }
            },
          ),
          const Divider(height: 1, indent: 56),
          _row(
            icon: Icons.fullscreen_rounded,
            title: tr('কল আসার স্ক্রিন', 'Incoming call screen'),
            subtitle: tr(
                '"Full-screen notifications" অনুমতি',
                '"Full-screen notifications" permission'),
            ok: fullScreen,
            onFix: () async {
              try {
                await FlutterCallkitIncoming
                    .requestFullIntentPermission();
              } catch (_) {}
            },
          ),
          const Divider(height: 1, indent: 56),
          _row(
            icon: Icons.battery_charging_full_rounded,
            title: tr('ব্যাটারি: Unrestricted', 'Battery: Unrestricted'),
            subtitle: tr(
                'না হলে ফোন ঘুমন্ত অবস্থায় কল আটকে দেয়',
                'Otherwise the phone blocks calls while asleep'),
            ok: battery,
            onFix: SystemSettings.requestBatteryUnrestricted,
          ),
          const Divider(height: 1, indent: 56),
          ListTile(
            leading: const Icon(Icons.ring_volume_rounded,
                color: tiyaBright),
            title: Text(tr('শেষ কল পুশ (এই ফোনে)',
                'Last call push (this phone)')),
            subtitle: Text(_when(lastPush)),
          ),
          const Divider(height: 1, indent: 56),
          ListTile(
            leading:
                const Icon(Icons.outgoing_mail, color: tiyaBright),
            title: Text(tr('শেষ কল পাঠানো (সার্ভার উত্তর)',
                'Last call sent (server reply)')),
            subtitle: Text(_when(lastSent)),
          ),
        ],
      ),
    );
  }
}

class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key});

  Future<void> _pickPhoto(BuildContext context) async {
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 256,
        maxHeight: 256,
        imageQuality: 70,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      final encoded = base64Encode(bytes);
      // Stored in the users doc (no Firebase Storage/Blaze), so it
      // must stay small: 256px JPEG is normally well under this cap.
      if (encoded.length > 150 * 1024) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(tr(
                'ছবিটা বেশি বড়। অন্য ছবি বেছে নিন।',
                'That photo is too large. Please choose another.',
              )),
            ),
          );
        }
        return;
      }
      final uid = auth.currentUser!.uid;
      await db.collection('users').doc(uid).set(
        {'photoBase64': encoded},
        SetOptions(merge: true),
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr(
              'প্রোফাইল ছবি বদলে গেছে।',
              'Profile photo updated.',
            )),
          ),
        );
      }
    } catch (e) {
      debugPrint('Profile photo pick failed: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr(
              'ছবি বদলানো যায়নি। আবার চেষ্টা করুন।',
              'Could not change the photo. Please try again.',
            )),
          ),
        );
      }
    }
  }

  Future<void> _photoOptions(
      BuildContext context, bool hasPhoto) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_rounded,
                  color: tiyaBright),
              title: Text(tr('গ্যালারি থেকে ছবি বেছে নিন',
                  'Choose photo from gallery')),
              onTap: () => Navigator.pop(sheetContext, 'pick'),
            ),
            if (hasPhoto)
              ListTile(
                leading: const Icon(Icons.delete_outline_rounded,
                    color: danger),
                title: Text(
                  tr('ছবি মুছে ফেলুন', 'Remove photo'),
                  style: const TextStyle(color: danger),
                ),
                onTap: () => Navigator.pop(sheetContext, 'remove'),
              ),
          ],
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    if (action == 'pick') {
      await _pickPhoto(context);
    } else if (action == 'remove') {
      final uid = auth.currentUser!.uid;
      await db.collection('users').doc(uid).set(
        {'photoBase64': ''},
        SetOptions(merge: true),
      );
    }
  }

  Future<void> _editName(BuildContext context, String current) async {
    final controller = TextEditingController(text: current);
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('নাম বদলান', 'Edit name')),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: tr('আপনার নাম', 'Your name'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(tr('বাতিল', 'Cancel')),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: Text(tr('সেভ', 'Save')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty) return;
    final uid = auth.currentUser!.uid;
    await db.collection('users').doc(uid).set(
      {'name': name},
      SetOptions(merge: true),
    );
  }

  Future<void> _changePassword(
      BuildContext context, String phone) async {
    final currentController = TextEditingController();
    final newController = TextEditingController();
    final confirmController = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('পাসওয়ার্ড বদলান', 'Change password')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: currentController,
              obscureText: true,
              decoration: InputDecoration(
                hintText: tr('বর্তমান পাসওয়ার্ড', 'Current password'),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: newController,
              obscureText: true,
              decoration: InputDecoration(
                hintText:
                    tr('নতুন পাসওয়ার্ড (কমপক্ষে ৬ অক্ষর)',
                        'New password (at least 6 characters)'),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: confirmController,
              obscureText: true,
              decoration: InputDecoration(
                hintText:
                    tr('নতুন পাসওয়ার্ড আবার লিখুন',
                        'Confirm new password'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('বাতিল', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('বদলান', 'Change')),
          ),
        ],
      ),
    );
    final current = currentController.text;
    final next = newController.text;
    final confirm = confirmController.text;
    currentController.dispose();
    newController.dispose();
    confirmController.dispose();
    if (ok != true || !context.mounted) return;
    void show(String message) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    }

    if (next.length < 6) {
      show(tr('পাসওয়ার্ড কমপক্ষে ৬ অক্ষরের হতে হবে।',
          'Password must be at least 6 characters.'));
      return;
    }
    if (next != confirm) {
      show(tr('দুটি নতুন পাসওয়ার্ড মিলছে না।',
          'The new passwords do not match.'));
      return;
    }
    try {
      final user = auth.currentUser!;
      final credential = EmailAuthProvider.credential(
        email: loginEmail(cleanPhone(phone)),
        password: current,
      );
      await user.reauthenticateWithCredential(credential);
      await user.updatePassword(next);
      show(tr('পাসওয়ার্ড বদলে গেছে।', 'Password changed.'));
    } on FirebaseAuthException catch (e) {
      if (e.code == 'wrong-password' ||
          e.code == 'invalid-credential') {
        show(tr('বর্তমান পাসওয়ার্ড ভুল।',
            'Current password is incorrect.'));
      } else {
        show(e.message ?? 'Password error.');
      }
    } catch (e) {
      show(tr('পাসওয়ার্ড বদলানো যায়নি: $e',
          'Could not change password: $e'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final uid = auth.currentUser!.uid;

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: db.collection('users').doc(uid).snapshots(),
      builder: (context, snapshot) {
        final user = snapshot.data?.data();
        final name = user?['name']?.toString() ?? 'DUET User';
        final phone = user?['phone']?.toString() ?? '';
        final photo = user?['photoBase64']?.toString();
        final hasPhoto = photo != null && photo.isNotEmpty;

        return ListView(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          children: [
            SectionTitle(title: tr('প্রোফাইল ও সেটিংস', 'Profile & Settings')),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 14),
                child: Row(
                  children: [
                    InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => _photoOptions(context, hasPhoto),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          UserAvatar(
                            name: name,
                            photoBase64: photo,
                            radius: 34,
                          ),
                          Positioned(
                            right: -2,
                            bottom: -2,
                            child: Container(
                              padding: const EdgeInsets.all(5),
                              decoration: const BoxDecoration(
                                color: tiyaBright,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                  Icons.camera_alt_rounded,
                                  size: 14,
                                  color: Colors.white),
                            ),
                          ),
                        ],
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
                              color: textHi,
                              fontSize: 19,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(phone,
                              style: const TextStyle(color: inkSoft)),
                          const SizedBox(height: 4),
                          Text(
                            tr('ছবিতে চাপ দিলে প্রোফাইল ছবি বদলাবে',
                                'Tap the photo to change it'),
                            style: const TextStyle(
                                color: blue, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 18),
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.person_rounded,
                        color: tiyaBright),
                    title: Text(tr('নাম বদলান', 'Edit name')),
                    subtitle: Text(name),
                    trailing: const Icon(Icons.chevron_right_rounded,
                        color: inkSoft),
                    onTap: () => _editName(context, name),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.language_rounded,
                        color: tiyaBright),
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
                    leading: const Icon(Icons.lock_rounded,
                        color: tiyaBright),
                    title:
                        Text(tr('পাসওয়ার্ড বদলান', 'Change password')),
                    trailing: const Icon(Icons.chevron_right_rounded,
                        color: inkSoft),
                    onTap: () => _changePassword(context, phone),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            Text(
              tr('কল অ্যালার্ট', 'Call alerts'),
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                color: textHi,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              tr('অ্যাপ বন্ধ থাকলেও কল আসার জন্য তিনটিই সবুজ থাকতে হবে।',
                  'All three must be green for calls to arrive when the app is closed.'),
              style: const TextStyle(color: inkSoft, fontSize: 12.5),
            ),
            const SizedBox(height: 10),
            const CallAlertsCard(),
            const SizedBox(height: 18),
            Card(
              child: ListTile(
                leading: const Icon(Icons.info_outline_rounded,
                    color: tiyaBright),
                title: const Text('DUET'),
                subtitle: Text(tr(
                    'বাংলাদেশ থেকে তৈরি মেসেজিং অ্যাপ • সংস্করণ 1.0.0',
                    'Messaging app made in Bangladesh • Version 1.0.0')),
              ),
            ),
            const SizedBox(height: 22),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: danger,
                side: const BorderSide(color: Color(0xFFFFC9C9)),
                backgroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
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
                await Presence.goOffline();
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

/// Ask the notification worker to ring the callee. The HTTP status
/// is checked and recorded (Profile > Call alerts): a silent worker
/// rejection used to look exactly like "call never arrives outside
/// the app". One retry with a force-refreshed ID token covers the
/// stale-token case.
Future<void> sendCallNotification(String callId) async {
  final user = auth.currentUser;
  if (user == null) return;
  for (var attempt = 0; attempt < 2; attempt++) {
    HttpClient? client;
    try {
      final idToken = await user.getIdToken(attempt > 0);
      if (idToken == null || idToken.isEmpty) return;
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 10);
      final request = await client
          .postUrl(Uri.parse(workerUrl))
          .timeout(const Duration(seconds: 15));
      request.headers
          .set(HttpHeaders.authorizationHeader, 'Bearer $idToken');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'type': 'call', 'callId': callId}));
      final response =
          await request.close().timeout(const Duration(seconds: 15));
      final body = await response.transform(utf8.decoder).join();
      unawaited(recordCallDiagnostic('duet_last_call_sent',
          'HTTP ${response.statusCode} $body'));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return;
      }
      debugPrint(
          'Call notification HTTP ${response.statusCode}: $body');
    } catch (e) {
      debugPrint('Call notification failed: $e');
      unawaited(recordCallDiagnostic(
          'duet_last_call_sent', 'error: $e'));
    } finally {
      client?.close(force: true);
    }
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
          session.screenVisible = true;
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
    session.screenVisible = true;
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
      bool isLive(String id) {
        final current = active.value;
        return current != null &&
            !current.finished &&
            current.callId == id;
      }

      bool isFresh(Map<String, dynamic>? data) {
        final created = data?['createdAt'] as Timestamp?;
        return created != null &&
            DateTime.now().difference(created.toDate()) <
                const Duration(seconds: 150);
      }

      // Native call UI left over from a killed process.
      try {
        final calls = await FlutterCallkitIncoming.activeCalls();
        for (final call in calls) {
          if (call.id.isEmpty || isLive(call.id)) continue;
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
            } else if (status == 'accepted' && !isFresh(data)) {
              // Media peer died with the old process: end it for both.
              // Fresh accepted calls are left alone: the user may
              // have just accepted from the closed-app call screen.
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
            if (isLive(doc.id) || isFresh(doc.data())) continue;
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
          if (isLive(doc.id)) continue;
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

/// On a cold start from the native call screen, Firebase Auth may
/// still be restoring from disk; Firestore writes made before that
/// are permission-denied. Wait briefly for the signed-in user.
Future<void> waitForAuth() async {
  if (auth.currentUser != null) return;
  try {
    await auth
        .authStateChanges()
        .firstWhere((user) => user != null)
        .timeout(const Duration(seconds: 6));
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
      await waitForAuth();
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
  String? otherPhoto;

  final localRenderer = RTCVideoRenderer();
  final remoteRenderer = RTCVideoRenderer();
  RTCPeerConnection? pc;
  MediaStream? localStream;

  Timer? ringTimer;
  Timer? elapsedTimer;
  Timer? disconnectTimer;
  Timer? connectTimer;
  Timer? candidateRetryTimer;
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
    // Profile photo for the call screen (both directions).
    unawaited(() async {
      try {
        final doc = await db.collection('users').doc(otherUid).get();
        otherPhoto = doc.data()?['photoBase64']?.toString();
        if (!finished) notifyListeners();
      } catch (_) {}
    }());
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
    final mediaConstraints = <String, dynamic>{
      'audio': true,
      'video': video
          ? {
              'facingMode': 'user',
              'width': {'ideal': 640},
              'height': {'ideal': 480},
            }
          : false,
    };
    try {
      try {
        localStream =
            await navigator.mediaDevices.getUserMedia(mediaConstraints);
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        localStream =
            await navigator.mediaDevices.getUserMedia(mediaConstraints);
      }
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
    // Defensive: halfway to the timeout, re-apply every remote ICE
    // candidate once. A candidate lost to a race (arrived before the
    // remote description, or before this phone finished launching)
    // otherwise leaves the call on "Connecting…" forever; adding a
    // duplicate candidate is harmless.
    candidateRetryTimer?.cancel();
    candidateRetryTimer = Timer(const Duration(seconds: 12), () async {
      if (finished || status == 'connected' || pc == null) return;
      try {
        await _flushPendingCandidates();
        final snap = await callRef.collection(theirCandidates).get();
        for (final doc in snap.docs) {
          final d = doc.data();
          try {
            await pc?.addCandidate(RTCIceCandidate(
              d['candidate']?.toString(),
              d['sdpMid']?.toString(),
              (d['sdpMLineIndex'] as num?)?.toInt(),
            ));
          } catch (_) {}
        }
        unawaited(recordCallDiagnostic('duet_last_call_push',
            'still connecting; re-applied ${snap.docs.length} candidates'));
      } catch (e) {
        debugPrint('Candidate re-apply failed: $e');
      }
    });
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
    candidateRetryTimer?.cancel();
    candidateRetryTimer = null;
    unawaited(recordCallDiagnostic(
        'duet_last_call_push', 'call connected'));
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
            backgroundColor: '#075E54',
            actionColor: '#25D366',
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
          !remoteDescriptionSet &&
          data['answer'] is Map) {
        if (!accepted) {
          accepted = true;
          status = 'accepted';
          _armConnectTimeout();
          unawaited(SoundFx.stopRingback());
          ringTimer?.cancel();
        }
        final answer = Map<String, dynamic>.from(data['answer'] as Map);
        try {
          await pc?.setRemoteDescription(RTCSessionDescription(
            answer['sdp']?.toString(),
            answer['type']?.toString(),
          ));
          remoteDescriptionSet = true;
          await _flushPendingCandidates();
        } catch (e) {
          // Not fatal yet: the next snapshot retries applying the
          // answer instead of leaving candidates queued forever.
          debugPrint('Set answer failed: $e');
          unawaited(recordCallDiagnostic(
              'duet_last_call_push', 'answer apply failed: $e'));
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
    unawaited(recordCallDiagnostic(
        'duet_last_call_push', 'accepted; connecting'));
    try {
      // Candidates first: queue everything the caller already sent
      // while this phone was closed/launching.
      _listenToCandidates();
      Map<String, dynamic>? offer;
      try {
        final snap = await callRef
            .snapshots()
            .firstWhere((doc) {
              final data = doc.data();
              return data?['offer'] is Map ||
                  data?['status'] == 'ended' ||
                  data?['status'] == 'rejected' ||
                  data?['status'] == 'missed';
            })
            .timeout(const Duration(seconds: 12));
        final raw = snap.data()?['offer'];
        if (raw is Map) offer = Map<String, dynamic>.from(raw);
      } catch (_) {}
      if (offer == null) {
        debugPrint('Accept failed: no offer from caller');
        unawaited(recordCallDiagnostic(
            'duet_last_call_push', 'accept failed: no offer'));
        await endCall(newStatus: 'ended');
        return;
      }
      await pc!.setRemoteDescription(RTCSessionDescription(
        offer['sdp']?.toString(),
        offer['type']?.toString(),
      ));
      remoteDescriptionSet = true;
      await _flushPendingCandidates();
      final answer = await pc!.createAnswer();
      await pc!.setLocalDescription(answer);
      await callRef.update({
        'status': 'accepted',
        'answer': {'type': answer.type, 'sdp': answer.sdp},
      });
      unawaited(recordCallDiagnostic(
          'duet_last_call_push', 'answer sent; connecting'));
    } catch (e) {
      debugPrint('Accept failed: $e');
      unawaited(recordCallDiagnostic(
          'duet_last_call_push', 'accept failed: $e'));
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
    candidateRetryTimer?.cancel();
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
                    borderRadius: BorderRadius.circular(999),
                    onTap: CallManager.instance.openCallScreen,
                    child: Ink(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(999),
                        gradient: const LinearGradient(
                          colors: [tiyaBright, blue],
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: tiyaBright.withValues(alpha: 0.35),
                            blurRadius: 18,
                            offset: const Offset(0, 6),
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
                                backgroundColor: danger,
                                child: Icon(
                                  Icons.call_end_rounded,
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

/// Avatar with expanding tiya rings while a call rings/connects.
class _PulsingAvatar extends StatefulWidget {
  final String name;
  final String? photoBase64;
  final bool pulsing;
  const _PulsingAvatar(
      {required this.name, this.photoBase64, required this.pulsing});

  @override
  State<_PulsingAvatar> createState() => _PulsingAvatarState();
}

class _PulsingAvatarState extends State<_PulsingAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.pulsing) _controller.repeat();
  }

  @override
  void didUpdateWidget(_PulsingAvatar old) {
    super.didUpdateWidget(old);
    if (widget.pulsing && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.pulsing && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 190,
      height: 190,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return Stack(
            alignment: Alignment.center,
            children: [
              for (var i = 0; i < 2; i++)
                Builder(builder: (context) {
                  final t = (_controller.value + i * 0.5) % 1.0;
                  final size = 118 + t * 66;
                  return Container(
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: Colors.white.withValues(
                            alpha: widget.pulsing
                                ? (1 - t) * 0.55
                                : 0.18),
                        width: 1.6,
                      ),
                    ),
                  );
                }),
              child!,
            ],
          );
        },
        child: Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2.5),
          ),
          child: UserAvatar(
              name: widget.name,
              photoBase64: widget.photoBase64,
              radius: 54),
        ),
      ),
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
    Color background = const Color(0x33FFFFFF),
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
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [tiyaBright, blue, navy],
          ),
        ),
        child: SafeArea(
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
                    _PulsingAvatar(
                      name: session.otherName,
                      photoBase64: session.otherPhoto,
                      pulsing: !session.accepted ||
                          session.status != 'connected',
                    ),
                    const SizedBox(height: 24),
                    Text(
                      session.otherName,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(session.statusText,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600)),
                    ),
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
                          background: danger,
                          size: 68,
                          onPressed: () => session.decline(),
                        ),
                        _controlButton(
                          icon: session.video
                              ? Icons.videocam_rounded
                              : Icons.call_rounded,
                          label: tr('ধরুন', 'Accept'),
                          background: const Color(0xFF25D366),
                          foreground: Colors.white,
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
                              : const Color(0x33FFFFFF),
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
                              : const Color(0x33FFFFFF),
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
                                ? const Color(0x33FFFFFF)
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
                          background: danger,
                          size: 68,
                          onPressed: () => session.endCall(),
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
}

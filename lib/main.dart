import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

const navy = Color(0xFF10264A);
const blue = Color(0xFF2864D7);
const pale = Color(0xFFEAF1FF);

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

String? pendingNotificationChatId;
String? openingNotificationChatId;

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(
  RemoteMessage message,
) async {
  await Firebase.initializeApp();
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

    final uri = Uri.parse(workerUrl);
    final request = await client.postUrl(uri).timeout(
      const Duration(seconds: 20),
    );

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

    final responseText = await response
        .transform(utf8.decoder)
        .join();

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

  final context = navigatorKey.currentContext;

  if (context == null) {
    pendingNotificationChatId = chatId;
    return;
  }

  openingNotificationChatId = chatId;
  pendingNotificationChatId = null;

  try {
    final chatSnapshot =
        await db.collection('chats').doc(chatId).get();

    if (!chatSnapshot.exists) return;

    final data = chatSnapshot.data()!;
    final members = List<String>.from(
      data['participants'] ?? [],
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

    final latestContext = navigatorKey.currentContext;

    if (latestContext == null ||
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
      final chatId = response.payload;

      if (chatId != null && chatId.isNotEmpty) {
        openNotificationChat(chatId);
      }
    },
  );

  final androidPlugin =
      localNotifications.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  await androidPlugin?.createNotificationChannel(duetChannel);

  await FirebaseMessaging.instance.requestPermission(
    alert: true,
    badge: true,
    sound: true,
  );

  FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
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
    final chatId = message.data['chatId']?.toString();

    if (chatId != null && chatId.isNotEmpty) {
      openNotificationChat(chatId);
    }
  });

  final initialMessage =
      await FirebaseMessaging.instance.getInitialMessage();

  if (initialMessage != null) {
    final chatId = initialMessage.data['chatId']?.toString();

    if (chatId != null && chatId.isNotEmpty) {
      pendingNotificationChatId = chatId;
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp();

  FirebaseMessaging.onBackgroundMessage(
    firebaseMessagingBackgroundHandler,
  );

  await setupNotifications();

  setupTokenListeners();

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

  final hour =
      date.hour % 12 == 0 ? 12 : date.hour % 12;

  final minute = date.minute.toString().padLeft(2, '0');
  final period = date.hour >= 12 ? 'PM' : 'AM';

  return '$hour:$minute $period';
}

class DuetApp extends StatelessWidget {
  const DuetApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'DUET',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: blue),
        scaffoldBackgroundColor: const Color(0xFFF7F9FC),
      ),
      home: const AuthGate(),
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
      showMessage('সঠিক ১১ সংখ্যার বাংলাদেশি মোবাইল নম্বর লিখুন।');
      return;
    }

    if (password.length < 6) {
      showMessage('পাসওয়ার্ড কমপক্ষে ৬ অক্ষরের হতে হবে।');
      return;
    }

    if (registering) {
      if (nameController.text.trim().isEmpty) {
        showMessage('আপনার নাম লিখুন।');
        return;
      }

      if (password != confirmController.text) {
        showMessage('দুটি পাসওয়ার্ড মিলছে না।');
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
          throw Exception('এই অ্যাকাউন্টের প্রোফাইল পাওয়া যায়নি।');
        }
      }
    } on FirebaseAuthException catch (e) {
      switch (e.code) {
        case 'email-already-in-use':
          showMessage('এই নম্বর দিয়ে আগে অ্যাকাউন্ট খোলা হয়েছে।');
          break;
        case 'user-not-found':
        case 'wrong-password':
        case 'invalid-credential':
          showMessage('মোবাইল নম্বর অথবা পাসওয়ার্ড ভুল।');
          break;
        case 'weak-password':
          showMessage('আরও শক্তিশালী পাসওয়ার্ড দিন।');
          break;
        case 'network-request-failed':
          showMessage('ইন্টারনেট সংযোগ পরীক্ষা করুন।');
          break;
        default:
          showMessage(e.message ?? 'অ্যাকাউন্টে সমস্যা হয়েছে।');
      }
    } catch (e) {
      showMessage('সমস্যা হয়েছে: $e');
    }

    if (mounted) {
      setState(() => loading = false);
    }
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
                const CircleAvatar(
                  radius: 43,
                  backgroundColor: pale,
                  child: Icon(Icons.chat, size: 43, color: blue),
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
                    'আপনার নাম',
                    Icons.person,
                  ),
                buildField(
                  phoneController,
                  'মোবাইল নম্বর',
                  Icons.phone,
                  keyboard: TextInputType.phone,
                ),
                buildField(
                  passwordController,
                  'পাসওয়ার্ড',
                  Icons.lock,
                  obscure: hidePassword,
                ),
                if (registering)
                  buildField(
                    confirmController,
                    'পাসওয়ার্ড আবার লিখুন',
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
                          ? 'পাসওয়ার্ড দেখুন'
                          : 'পাসওয়ার্ড লুকান',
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
                            registering ? 'রেজিস্ট্রেশন' : 'লগইন',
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
                        ? 'আগে অ্যাকাউন্ট আছে? লগইন করুন'
                        : 'নতুন অ্যাকাউন্ট খুলুন',
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'পরীক্ষামূলক সংস্করণ • OTP ছাড়াই',
                  style: TextStyle(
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
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int selectedTab = 0;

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
      body: pages[selectedTab],
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedTab,
        onDestinationSelected: (index) {
          setState(() => selectedTab = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            label: 'Chats',
          ),
          NavigationDestination(
            icon: Icon(Icons.people_outline),
            label: 'Contacts',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline),
            label: 'Profile',
          ),
        ],
      ),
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
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 22, 20, 5),
          child: Text(
            'Your messages',
            style: TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.bold,
              color: navy,
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            'Stay connected with DUET.',
            style: TextStyle(color: Colors.blueGrey),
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
                return const Center(
                  child: Text('চ্যাট লোড করা যায়নি।'),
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
                return const Center(
                  child: Text(
                    'এখনো কোনো চ্যাট নেই। Contacts থেকে কাউকে খুঁজুন।',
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

                      return Card(
                        color: Colors.white,
                        margin: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 5,
                        ),
                        child: ListTile(
                          leading: const CircleAvatar(
                            backgroundColor: pale,
                            child: Icon(Icons.person, color: blue),
                          ),
                          title: Text(
                            name,
                            style: const TextStyle(
                              color: navy,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          subtitle: Text(
                            chat['lastMessage'] ?? 'চ্যাট শুরু করুন',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () {
                            openChatRoom(context, otherUid, name);
                          },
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
        errorText = 'সঠিক ১১ সংখ্যার মোবাইল নম্বর লিখুন।';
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
        errorText = 'এই নম্বরে কোনো DUET অ্যাকাউন্ট পাওয়া যায়নি।';
      } else if (result.docs.first.id == auth.currentUser!.uid) {
        errorText = 'এটি আপনার নিজের নম্বর।';
      } else {
        foundUser = result.docs.first.data();
      }
    } catch (e) {
      errorText = 'খুঁজতে সমস্যা হয়েছে: $e';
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
          const Text(
            'Find people',
            style: TextStyle(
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
              hintText: 'মোবাইল নম্বর লিখুন',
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
                leading: const CircleAvatar(
                  backgroundColor: pale,
                  child: Icon(Icons.person, color: blue),
                ),
                title: Text(foundUser!['name'] ?? 'DUET User'),
                subtitle: Text(foundUser!['phone'] ?? ''),
                trailing: const Icon(Icons.chat, color: blue),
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
      SnackBar(content: Text('চ্যাট খুলতে সমস্যা হয়েছে: $e')),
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

  bool sending = false;
  bool isNearBottom = true;
  bool firstSnapshotLoaded = false;

  int newMessagesCount = 0;

  final Set<String> knownMessageIds = {};

  CollectionReference<Map<String, dynamic>> get messages {
    return db
        .collection('chats')
        .doc(widget.chatId)
        .collection('messages');
  }

  void scrollToBottom({bool clearCount = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scrollController.hasClients) return;

      scrollController.animateTo(
        scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 300),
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

    if (nearBottom != isNearBottom) {
      isNearBottom = nearBottom;
    }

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

      if (docs.isNotEmpty) {
        scrollToBottom();
      }

      return;
    }

    final newDocs = docs
        .where((doc) => !knownMessageIds.contains(doc.id))
        .toList();

    if (newDocs.isEmpty) return;

    for (final doc in newDocs) {
      knownMessageIds.add(doc.id);
    }

    final uid = auth.currentUser!.uid;

    final ownNewMessage = newDocs.any(
      (doc) => doc.data()['senderId'] == uid,
    );

    final incomingCount = newDocs
        .where((doc) => doc.data()['senderId'] != uid)
        .length;

    if (isNearBottom || ownNewMessage) {
      scrollToBottom();
    } else if (incomingCount > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;

        setState(() {
          newMessagesCount += incomingCount;
        });
      });
    }
  }

  Future<void> sendMessage() async {
    final text = controller.text.trim();

    if (text.isEmpty || sending) return;

    setState(() => sending = true);
    controller.clear();

    try {
      final uid = auth.currentUser!.uid;
      final members = [uid, widget.otherUid]..sort();

      final batch = db.batch();
      final messageRef = messages.doc();

      batch.set(messageRef, {
        'senderId': uid,
        'text': text,
        'createdAt': FieldValue.serverTimestamp(),
        'deliveredTo': [uid],
        'readBy': [uid],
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

      await batch.commit();

      // Notification request is separate from message sending.
      // A Worker failure will not undo the Firestore message.
      unawaited(
        sendWorkerNotification(
          chatId: widget.chatId,
          messageId: messageRef.id,
        ),
      );
    } catch (e) {
      controller.text = text;

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('মেসেজ পাঠানো যায়নি: $e')),
        );
      }
    }

    if (mounted) {
      setState(() => sending = false);
    }
  }

  Future<void> updateMessageStatus(
    QuerySnapshot<Map<String, dynamic>> snapshot,
  ) async {
    final uid = auth.currentUser!.uid;
    final batch = db.batch();
    bool hasChanges = false;

    for (final doc in snapshot.docs) {
      final data = doc.data();

      if (data['senderId'] == uid) continue;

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
      try {
        await batch.commit();
      } catch (e) {
        debugPrint('Message status update failed: $e');
      }
    }
  }

  @override
  void initState() {
    super.initState();
    scrollController.addListener(onScroll);
  }

  @override
  void dispose() {
    scrollController.removeListener(onScroll);
    controller.dispose();
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final uid = auth.currentUser!.uid;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        title: Row(
          children: [
            const CircleAvatar(
              backgroundColor: pale,
              child: Icon(Icons.person, color: blue),
            ),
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
      ),
      body: Column(
        children: [
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: messages.orderBy('createdAt').snapshots(),
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return const Center(
                    child: Text('মেসেজ লোড করা যায়নি।'),
                  );
                }

                if (!snapshot.hasData) {
                  return const Center(
                    child: CircularProgressIndicator(),
                  );
                }

                final docs = snapshot.data!.docs;

                processNewMessages(docs);
                updateMessageStatus(snapshot.data!);

                if (docs.isEmpty) {
                  return const Center(
                    child: Text(
                      'Start a conversation',
                      style: TextStyle(color: Colors.blueGrey),
                    ),
                  );
                }

                return Stack(
                  children: [
                    ListView.builder(
                      controller: scrollController,
                      padding: const EdgeInsets.all(15),
                      itemCount: docs.length,
                      itemBuilder: (context, index) {
                        final data = docs[index].data();
                        final mine = data['senderId'] == uid;

                        final delivered =
                            List<String>.from(
                          data['deliveredTo'] ?? [],
                        );

                        final readBy =
                            List<String>.from(
                          data['readBy'] ?? [],
                        );

                        final seen = readBy.contains(widget.otherUid);
                        final received =
                            delivered.contains(widget.otherUid);

                        final timestamp =
                            data['createdAt'] as Timestamp?;

                        return Align(
                          alignment: mine
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Container(
                            constraints: const BoxConstraints(
                              maxWidth: 290,
                            ),
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(13),
                            decoration: BoxDecoration(
                              color: mine ? blue : Colors.white,
                              borderRadius: BorderRadius.circular(17),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  data['text'] ?? '',
                                  style: TextStyle(
                                    color: mine ? Colors.white : navy,
                                    fontSize: 15,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      formatTime(timestamp),
                                      style: TextStyle(
                                        color: mine
                                            ? Colors.white70
                                            : Colors.blueGrey,
                                        fontSize: 10,
                                      ),
                                    ),
                                    if (mine) ...[
                                      const SizedBox(width: 5),
                                      Icon(
                                        seen
                                            ? Icons.done_all
                                            : received
                                                ? Icons.done_all
                                                : Icons.check,
                                        size: 15,
                                        color: seen
                                            ? Colors.lightBlueAccent
                                            : Colors.white70,
                                      ),
                                    ],
                                  ],
                                ),
                                if (mine && seen)
                                  const Text(
                                    'Seen',
                                    style: TextStyle(
                                      color: Colors.lightBlueAccent,
                                      fontSize: 10,
                                    ),
                                  ),
                              ],
                            ),
                          ),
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
                            onPressed: () {
                              scrollToBottom();
                            },
                            icon: const Icon(Icons.arrow_downward),
                            label: Text(
                              '$newMessagesCount New '
                              '${newMessagesCount == 1 ? 'Message' : 'Messages'}',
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
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => sendMessage(),
                      decoration: InputDecoration(
                        hintText: 'Write a message...',
                        filled: true,
                        fillColor: Colors.white,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 17,
                          vertical: 12,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(25),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  CircleAvatar(
                    radius: 24,
                    backgroundColor: blue,
                    child: IconButton(
                      onPressed: sending ? null : sendMessage,
                      icon: const Icon(
                        Icons.send_rounded,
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

        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircleAvatar(
                radius: 40,
                backgroundColor: pale,
                child: Icon(Icons.person, size: 42, color: blue),
              ),
              const SizedBox(height: 12),
              Text(
                user?['name'] ?? 'DUET User',
                style: const TextStyle(
                  fontSize: 22,
                  color: navy,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(user?['phone'] ?? ''),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: () async {
                  await removeCurrentFcmToken();
                  await auth.signOut();
                },
                icon: const Icon(Icons.logout),
                label: const Text('লগআউট'),
              ),
            ],
          ),
        );
      },
    );
  }
}

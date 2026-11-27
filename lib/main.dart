import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  try {
    await Firebase.initializeApp();
  } catch (e) {
    debugPrint('Firebase initialization error: $e');
  }

  runApp(const DuetApp());
}

const navy = Color(0xFF10264A);
const blue = Color(0xFF2864D7);
const pale = Color(0xFFEAF1FF);

class DuetApp extends StatelessWidget {
  const DuetApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DUET',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: blue),
        scaffoldBackgroundColor: const Color(0xFFF7F9FC),
      ),
      home: const HomeScreen(),
    );
  }
}

class ChatMessage {
  final String text;
  final bool isMe;
  final DateTime sentAt;

  ChatMessage({
    required this.text,
    required this.isMe,
    required this.sentAt,
  });

  Map<String, dynamic> toJson() => {
        'text': text,
        'isMe': isMe,
        'sentAt': sentAt.toIso8601String(),
      };

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    return ChatMessage(
      text: json['text'],
      isMe: json['isMe'],
      sentAt: DateTime.parse(json['sentAt']),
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
  final List<ChatMessage> messages = [];
  bool loading = true;
  bool firebaseAvailable = false;

  @override
  void initState() {
    super.initState();
    checkFirebase();
    loadMessages();
  }

  Future<void> checkFirebase() async {
    try {
      await FirebaseFirestore.instance
          .collection('duet_test')
          .limit(1)
          .get();

      if (mounted) {
        setState(() => firebaseAvailable = true);
      }
    } catch (e) {
      debugPrint('Firestore connection: $e');
      if (mounted) {
        setState(() => firebaseAvailable = false);
      }
    }
  }

  Future<void> loadMessages() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('duet_local_chat') ?? '[]';
      final decoded = jsonDecode(raw) as List;

      messages.addAll(
        decoded.map(
          (e) => ChatMessage.fromJson(
            Map<String, dynamic>.from(e),
          ),
        ),
      );
    } catch (e) {
      debugPrint('Message loading error: $e');
    }

    if (mounted) {
      setState(() => loading = false);
    }
  }

  Future<void> saveMessages() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      'duet_local_chat',
      jsonEncode(messages.map((m) => m.toJson()).toList()),
    );
  }

  void openChat() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          messages: messages,
          onChanged: () async {
            await saveMessages();
            if (mounted) setState(() {});
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      chatHome(),
      const ComingSoonPage(
        icon: Icons.call,
        title: 'Calls',
        detail: 'Voice and video calls coming soon.',
      ),
      const ComingSoonPage(
        icon: Icons.people,
        title: 'Contacts',
        detail: 'Find friends using phone numbers.',
      ),
      const ComingSoonPage(
        icon: Icons.person,
        title: 'Profile',
        detail: 'Your DUET profile.',
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'DUET',
          style: TextStyle(
            fontWeight: FontWeight.w900,
            letterSpacing: 2,
            color: navy,
          ),
        ),
        backgroundColor: Colors.white,
        actions: [
          IconButton(
            onPressed: () {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Search coming soon'),
                ),
              );
            },
            icon: const Icon(Icons.search),
          ),
        ],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : pages[selectedTab],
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
            icon: Icon(Icons.call_outlined),
            label: 'Calls',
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

  Widget chatHome() {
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
        const SizedBox(height: 20),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15),
          child: Card(
            color: Colors.white,
            child: ListTile(
              onTap: openChat,
              contentPadding: const EdgeInsets.all(12),
              leading: const CircleAvatar(
                radius: 28,
                backgroundColor: pale,
                child: Icon(Icons.person, color: blue, size: 30),
              ),
              title: const Text(
                'DUET Demo Chat',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: navy,
                ),
              ),
              subtitle: const Text('Tap to open chat'),
              trailing: const Icon(Icons.chevron_right),
            ),
          ),
        ),
        if (messages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(20),
            child: Text(
              '${messages.length} saved messages',
              style: const TextStyle(color: Colors.blueGrey),
            ),
          ),
        const Spacer(),
        Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Text(
              firebaseAvailable
                  ? 'DUET • Firebase connected'
                  : 'DUET • Made for connection',
              style: const TextStyle(color: Colors.blueGrey),
            ),
          ),
        ),
      ],
    );
  }
}

class ChatScreen extends StatefulWidget {
  final List<ChatMessage> messages;
  final Future<void> Function() onChanged;

  const ChatScreen({
    super.key,
    required this.messages,
    required this.onChanged,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final controller = TextEditingController();
  final scrollController = ScrollController();

  Future<void> send() async {
    final value = controller.text.trim();

    if (value.isEmpty) return;

    setState(() {
      widget.messages.add(
        ChatMessage(
          text: value,
          isMe: true,
          sentAt: DateTime.now(),
        ),
      );
      controller.clear();
    });

    await widget.onChanged();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scrollController.hasClients) {
        scrollController.animateTo(
          scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    controller.dispose();
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        title: const Row(
          children: [
            CircleAvatar(
              backgroundColor: pale,
              child: Icon(Icons.person, color: blue),
            ),
            SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'DUET Demo Chat',
                  style: TextStyle(fontSize: 16, color: navy),
                ),
                Text(
                  'Local prototype',
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.blueGrey,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: const Color(0xFFFFF5D9),
            padding: const EdgeInsets.all(9),
            child: const Text(
              'Demo mode: messages are saved on this phone only.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: Color(0xFF765A19),
              ),
            ),
          ),
          Expanded(
            child: widget.messages.isEmpty
                ? const Center(
                    child: Text(
                      'Start a conversation',
                      style: TextStyle(color: Colors.blueGrey),
                    ),
                  )
                : ListView.builder(
                    controller: scrollController,
                    padding: const EdgeInsets.all(16),
                    itemCount: widget.messages.length,
                    itemBuilder: (context, index) {
                      final message = widget.messages[index];

                      return Align(
                        alignment: message.isMe
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          constraints: const BoxConstraints(
                            maxWidth: 290,
                          ),
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(13),
                          decoration: BoxDecoration(
                            color: message.isMe ? blue : Colors.white,
                            borderRadius: BorderRadius.circular(17),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                message.text,
                                style: TextStyle(
                                  color: message.isMe
                                      ? Colors.white
                                      : navy,
                                  fontSize: 15,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '${message.sentAt.hour.toString().padLeft(2, '0')}:${message.sentAt.minute.toString().padLeft(2, '0')}',
                                style: TextStyle(
                                  color: message.isMe
                                      ? Colors.white70
                                      : Colors.blueGrey,
                                  fontSize: 10,
                                ),
                              ),
                            ],
                          ),
                        ),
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
                      onSubmitted: (_) => send(),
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
                      onPressed: send,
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

class ComingSoonPage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;

  const ComingSoonPage({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 38,
              backgroundColor: pale,
              child: Icon(icon, size: 38, color: blue),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(
                color: navy,
                fontWeight: FontWeight.bold,
                fontSize: 22,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.blueGrey),
            ),
            const SizedBox(height: 14),
            const Chip(label: Text('Coming soon')),
          ],
        ),
      ),
    );
  }
}

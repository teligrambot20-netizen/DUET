# DUET Starter Prototype

This is a Flutter starter app for the DUET Android/iOS concept.

## What works now
- DUET-branded chat interface
- Send text messages in a local demo chat
- Messages persist locally on the same device using SharedPreferences
- Calls, Contacts and Profile sections are visible as coming soon

## Important limitation
This prototype does NOT send messages to another phone. Local messages are stored only on the device where they were typed. Cross-device messaging requires a backend such as Firebase (or another server) and user authentication.

## Run it
1. Install Flutter SDK and Android Studio (or Xcode on macOS for iOS builds).
2. Extract this project.
3. Open a terminal in the project folder.
4. Run:
   flutter pub get
   flutter run

To build an Android APK:
   flutter build apk --release

For iPhone builds, use macOS with Xcode:
   flutter build ios --release

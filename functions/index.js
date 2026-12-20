const { initializeApp } = require("firebase-admin/app");
const { getFirestore } = require("firebase-admin/firestore");
const { getMessaging } = require("firebase-admin/messaging");

const { onDocumentCreated } = require("firebase-functions/v2/firestore");

initializeApp();

const db = getFirestore();

exports.sendDuetNotification = onDocumentCreated(
  "chats/{chatId}/messages/{messageId}",
  async (event) => {
    const message = event.data.data();
    const chatId = event.params.chatId;

    const senderId = message.senderId;
    const messageText =
      message.type === "voice"
        ? "🎤 ভয়েস মেসেজ"
        : message.text;

    if (!senderId || !messageText) {
      return;
    }

    const chatRef = db.collection("chats").doc(chatId);
    const chatSnap = await chatRef.get();

    if (!chatSnap.exists) {
      return;
    }

    const participants = chatSnap.data().participants || [];

    const recipients = participants.filter(
      (uid) => uid !== senderId
    );

    if (recipients.length === 0) {
      return;
    }

    const senderSnap = await db
      .collection("users")
      .doc(senderId)
      .get();

    const senderName = senderSnap.exists
      ? senderSnap.data().name || "DUET User"
      : "DUET User";

    for (const recipientId of recipients) {
      const tokenSnap = await db
        .collection("users")
        .doc(recipientId)
        .collection("fcmTokens")
        .get();

      const tokens = tokenSnap.docs.map((doc) => ({
        token: doc.data().token || doc.id,
        ref: doc.ref,
      }));

      if (tokens.length === 0) {
        continue;
      }

      const response = await getMessaging().sendEachForMulticast({
        tokens: tokens.map((item) => item.token),

        notification: {
          title: senderName,
          body: messageText,
        },

        data: {
          chatId: chatId,
          senderId: senderId,
          type: "chat_message",
        },

        android: {
          priority: "high",
          notification: {
            channelId: "duet_messages",
            sound: "default",
          },
        },
      });

      const invalidTokens = [];

      response.responses.forEach((result, index) => {
        if (
          !result.success &&
          (
            result.error.code === "messaging/invalid-registration-token" ||
            result.error.code === "messaging/registration-token-not-registered"
          )
        ) {
          invalidTokens.push(tokens[index].ref.delete());
        }
      });

      await Promise.all(invalidTokens);
    }
  }
);

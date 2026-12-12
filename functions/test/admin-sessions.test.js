const assert = require("node:assert/strict");
const { after, test } = require("node:test");
if (!process.env.FIRESTORE_EMULATOR_HOST) {
  throw new Error("Run session tests with the Firestore emulator.");
}

const { getFirestore, Timestamp } = require("firebase-admin/firestore");
const cloudFunctions = require("../index");
const firestore = getFirestore();
const uid = "admin-session-test-user";
const roleVersion = 8;
const authRequest = (data = {}) => ({
  auth: {
    uid,
    token: {
      teamMember: true,
      adminRoleVersion: roleVersion,
      email: "session-test@example.com",
      name: "Session Test",
    },
  },
  data,
});

after(async () => {
  const sessions = await firestore
    .collection("adminSessions")
    .where("uid", "==", uid)
    .get();
  const batch = firestore.batch();
  sessions.docs.forEach((session) => batch.delete(session.ref));
  batch.delete(firestore.collection("adminRoles").doc(uid));
  batch.delete(firestore.collection("adminActivityPresence").doc(uid));
  const dailyActivity = await firestore
    .collection("adminDailyActivity")
    .where("uid", "==", uid)
    .get();
  dailyActivity.docs.forEach((entry) => batch.delete(entry.ref));
  const activityEvents = await firestore
    .collection("adminActivityEvents")
    .where("actorUid", "==", uid)
    .get();
  activityEvents.docs.forEach((entry) => batch.delete(entry.ref));
  await batch.commit();
});

test("admin sessions record login, bounded active time, and explicit logout", async () => {
  await firestore.collection("adminRoles").doc(uid).set({
    role: "team_member",
    version: roleVersion,
    permissions: {},
  });

  const opened = await cloudFunctions.startAdminSession.run(
    authRequest({ sessionId: null }),
  );
  assert.equal(typeof opened.sessionId, "string");

  const sessionRef = firestore
    .collection("adminSessions")
    .doc(opened.sessionId);
  const previousHeartbeat = Timestamp.fromMillis(Date.now() - 60 * 1000);
  await sessionRef.update({ lastHeartbeatAt: previousHeartbeat });
  await firestore.collection("adminActivityPresence").doc(uid).update({
    lastActiveAt: previousHeartbeat,
    lastSessionId: opened.sessionId,
  });

  const heartbeat = await cloudFunctions.heartbeatAdminSession.run(
    authRequest({ sessionId: opened.sessionId, active: true }),
  );
  assert.equal(heartbeat.accepted, true);
  assert.ok(heartbeat.creditedSeconds >= 50);
  assert.ok(heartbeat.creditedSeconds <= 90);

  const dailyActivity = await firestore
    .collection("adminDailyActivity")
    .where("uid", "==", uid)
    .get();
  assert.equal(dailyActivity.size, 1);
  assert.ok(dailyActivity.docs[0].data().activeSeconds >= 50);

  const duplicateHeartbeat = await cloudFunctions.heartbeatAdminSession.run(
    authRequest({ sessionId: opened.sessionId, active: false }),
  );
  assert.equal(duplicateHeartbeat.accepted, false);

  const reopened = await cloudFunctions.startAdminSession.run(
    authRequest({ sessionId: opened.sessionId }),
  );
  assert.equal(reopened.sessionId, opened.sessionId);

  await cloudFunctions.endAdminSession.run(
    authRequest({ sessionId: opened.sessionId }),
  );
  const ended = (await sessionRef.get()).data();
  assert.equal(ended.endReason, "logout");
  assert.equal(ended.endTimeEstimated, false);
  await assert.rejects(
    cloudFunctions.heartbeatAdminSession.run(
      authRequest({ sessionId: opened.sessionId, active: true }),
    ),
  );
});

test("admin action events use verified identity and reject unapproved paths", async () => {
  const result = await cloudFunctions.recordAdminActivity.run(
    authRequest({
      operation: "update",
      targetPath: "users/target-user",
      changedFields: ["isBanned"],
    }),
  );
  const event = (
    await firestore.collection("adminActivityEvents").doc(result.eventId).get()
  ).data();

  assert.equal(event.actorUid, uid);
  assert.equal(event.actorRole, "team_member");
  assert.equal(event.targets[0].targetPath, "users/target-user");
  assert.ok(event.createdAt instanceof Timestamp);
  await assert.rejects(
    cloudFunctions.recordAdminActivity.run(
      authRequest({
        operation: "delete",
        targetPath: "adminRoles/super-user",
        changedFields: [],
      }),
    ),
  );
});

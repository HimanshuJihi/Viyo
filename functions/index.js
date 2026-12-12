const { initializeApp } = require("firebase-admin/app");
const { getAuth } = require("firebase-admin/auth");
const {
  FieldValue,
  getFirestore,
  Timestamp,
} = require("firebase-admin/firestore");
const { onCall, HttpsError } = require("firebase-functions/v2/https");

initializeApp();
const auth = getAuth();
const firestore = getFirestore();

const SUPERADMIN_EMAILS = new Set([
  "nshuhima246@gmail.com",
  "manahoo09@zohomail.in",
  "himanshusainiaggarwal@gmail.com",
  "viyoudotin@gmail.com",
]);

const TEAM_PERMISSION_KEYS = [
  "canAccessReported",
  "canAccessMonetization",
  "canAccessAudienceAnalytics",
  "canAccessCopyright",
  "canAccessHeadlines",
  "canAccessVast",
  "canAccessPromotions",
  "canAccessUsers",
  "canAccessFeedbacks",
];
const ADMIN_SESSION_STALE_MS = 2 * 60 * 1000;
const MIN_HEARTBEAT_INTERVAL_MS = 30 * 1000;
const MAX_ACTIVE_HEARTBEAT_GAP_SECONDS = 90;
const MAX_AUDIT_TARGETS_PER_EVENT = 50;
const AUDITABLE_COLLECTIONS = new Set([
  "blogs",
  "copyright_claims",
  "feedbacks",
  "notifications",
  "playlists",
  "promotions",
  "reports",
  "settings",
  "users",
  "withdrawals",
]);

function isValidSessionId(value) {
  return (
    typeof value === "string" &&
    /^[A-Za-z0-9_-]{1,150}$/.test(value)
  );
}

function getVerifiedEmail(request) {
  const email = request.auth?.token?.email;
  if (
    typeof email !== "string" ||
    request.auth.token.email_verified !== true
  ) {
    throw new HttpsError(
      "permission-denied",
      "A verified account is required for admin access.",
    );
  }
  return email.toLowerCase();
}

async function requireCurrentAdmin(request) {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to continue.");
  }

  const role = await firestore
    .collection("adminRoles")
    .doc(request.auth.uid)
    .get();
  if (
    !role.exists ||
    role.data().version !== request.auth.token.adminRoleVersion
  ) {
    throw new HttpsError(
      "permission-denied",
      "Admin access changed. Sign in again to continue.",
    );
  }

  const roleName = role.data().role;
  const isSuperadmin =
    roleName === "superadmin" && request.auth.token.superAdmin === true;
  const isTeamMember =
    roleName === "team_member" && request.auth.token.teamMember === true;
  if (!isSuperadmin && !isTeamMember) {
    throw new HttpsError("permission-denied", "Admin access is required.");
  }

  return {
    uid: request.auth.uid,
    role: isSuperadmin ? "superadmin" : "team_member",
    roleVersion: role.data().version,
    email: request.auth.token.email || "",
    name: request.auth.token.name || "",
  };
}

async function requireSuperadmin(request) {
  const identity = await requireCurrentAdmin(request);
  if (identity.role !== "superadmin") {
    throw new HttpsError("permission-denied", "Superadmin access is required.");
  }
  return identity;
}

function getIndiaDayKey(timestampMs) {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Kolkata",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(new Date(timestampMs));
  const part = (type) => parts.find((value) => value.type === type).value;
  return `${part("year")}-${part("month")}-${part("day")}`;
}

function splitActiveSecondsByDay(startMs, endMs) {
  const elapsedSeconds = Math.floor((endMs - startMs) / 1000);
  if (
    elapsedSeconds <= 0 ||
    elapsedSeconds > MAX_ACTIVE_HEARTBEAT_GAP_SECONDS
  ) {
    return [];
  }

  const startDay = getIndiaDayKey(startMs);
  const endDay = getIndiaDayKey(endMs);
  if (startDay === endDay) {
    return [{ dayKey: endDay, seconds: elapsedSeconds }];
  }

  const midnightInIndia = Date.parse(`${endDay}T00:00:00+05:30`);
  const beforeMidnight = Math.max(
    0,
    Math.floor((midnightInIndia - startMs) / 1000),
  );
  const afterMidnight = Math.max(0, elapsedSeconds - beforeMidnight);
  return [
    { dayKey: startDay, seconds: beforeMidnight },
    { dayKey: endDay, seconds: afterMidnight },
  ].filter((entry) => entry.seconds > 0);
}

function normalizePermissions(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new HttpsError("invalid-argument", "Permissions must be an object.");
  }

  const allowedKeys = new Set(TEAM_PERMISSION_KEYS);
  if (Object.keys(value).some((key) => !allowedKeys.has(key))) {
    throw new HttpsError("invalid-argument", "Unknown permission provided.");
  }

  return Object.fromEntries(
    TEAM_PERMISSION_KEYS.map((key) => {
      if (value[key] !== undefined && typeof value[key] !== "boolean") {
        throw new HttpsError(
          "invalid-argument",
          "Every permission must be true or false.",
        );
      }
      return [key, value[key] === true];
    }),
  );
}

function normalizeAuditTarget(value) {
  const operation = value?.operation;
  const targetPath = value?.targetPath;
  if (!["create", "set", "update", "delete"].includes(operation)) {
    throw new HttpsError("invalid-argument", "An audit operation is invalid.");
  }
  if (typeof targetPath !== "string" || targetPath.length > 500) {
    throw new HttpsError("invalid-argument", "An audit target is invalid.");
  }
  const segments = targetPath.split("/");
  if (
    segments.length < 2 ||
    segments.length % 2 !== 0 ||
    segments.some((segment) => !segment || segment === "." || segment === "..") ||
    !AUDITABLE_COLLECTIONS.has(segments[0])
  ) {
    throw new HttpsError("invalid-argument", "The audit target is not allowed.");
  }

  const rawFields = value.changedFields ?? [];
  if (
    !Array.isArray(rawFields) ||
    rawFields.some((field) => typeof field !== "string")
  ) {
    throw new HttpsError("invalid-argument", "Changed fields must be a list.");
  }
  const changedFields = rawFields.slice(0, 40).map((field) => field.slice(0, 100));
  return {
    operation,
    targetPath,
    changedFields,
    changedFieldsTruncated: rawFields.length > changedFields.length,
  };
}

function normalizeAdminActivity(data) {
  if (data?.operation === "batch") {
    if (
      !Array.isArray(data.operations) ||
      data.operations.length === 0 ||
      data.operations.length > MAX_AUDIT_TARGETS_PER_EVENT
    ) {
      throw new HttpsError("invalid-argument", "The batch audit is invalid.");
    }
    const targetCount = data.targetCount;
    if (
      !Number.isInteger(targetCount) ||
      targetCount < data.operations.length ||
      targetCount > 5000
    ) {
      throw new HttpsError("invalid-argument", "The batch size is invalid.");
    }
    return {
      operation: "batch",
      targetCount,
      targets: data.operations.map(normalizeAuditTarget),
      truncated:
        targetCount > data.operations.length ||
        data.operations.some((target) => target.changedFieldsTruncated),
    };
  }

  const target = normalizeAuditTarget(data);
  return {
    operation: target.operation,
    targetCount: 1,
    targets: [target],
    truncated: target.changedFieldsTruncated,
  };
}

async function writeAdminActivity(identity, activity) {
  const normalized = normalizeAdminActivity(activity);
  const reference = await firestore.collection("adminActivityEvents").add({
    actorUid: identity.uid,
    actorName: identity.name || "",
    actorEmail: identity.email || "",
    actorRole: identity.role,
    actorRoleVersion: identity.roleVersion,
    operation: normalized.operation,
    targetCount: normalized.targetCount,
    targets: normalized.targets,
    truncated: normalized.truncated || false,
    source: "admin_panel",
    createdAt: FieldValue.serverTimestamp(),
  });
  return reference.id;
}

exports.ensureSuperadminClaims = onCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to continue.");
  }

  const email = getVerifiedEmail(request);
  if (!SUPERADMIN_EMAILS.has(email)) {
    throw new HttpsError(
      "permission-denied",
      "This account is not an approved superadmin.",
    );
  }

  const user = await auth.getUser(request.auth.uid);
  const roleRef = firestore.collection("adminRoles").doc(user.uid);
  const previousRole = await roleRef.get();
  const previousVersion = previousRole.data()?.version || 0;
  const currentVersion = user.customClaims?.adminRoleVersion;
  if (
    previousRole.data()?.role === "superadmin" &&
    previousRole.data()?.version === currentVersion &&
    user.customClaims?.superAdmin === true
  ) {
    return { superAdmin: true };
  }

  const version = previousVersion + 1;
  const previousClaims = user.customClaims || {};
  const claims = {
    ...previousClaims,
    superAdmin: true,
    adminRoleVersion: version,
  };
  delete claims.teamMember;
  delete claims.teamPermissions;

  try {
    await auth.setCustomUserClaims(user.uid, claims);
    await roleRef.set({ role: "superadmin", version });
  } catch (error) {
    console.error("Could not provision superadmin access:", error);
    try {
      await auth.setCustomUserClaims(user.uid, previousClaims);
      if (previousRole.exists) {
        await roleRef.set(previousRole.data());
      } else {
        await roleRef.delete();
      }
    } catch (rollbackError) {
      console.error("Could not roll back superadmin access:", rollbackError);
    }
    throw new HttpsError("internal", "Could not safely provision admin access.");
  }

  return { superAdmin: true };
});

exports.setTeamMemberPermissions = onCall(async (request) => {
  const identity = await requireSuperadmin(request);

  const uid = request.data?.uid;
  if (typeof uid !== "string" || !uid.trim()) {
    throw new HttpsError("invalid-argument", "A team member UID is required.");
  }

  const permissions = normalizePermissions(request.data?.permissions);
  const hasAnyPermission = Object.values(permissions).some(Boolean);
  const target = await auth.getUser(uid);
  const targetEmail = target.email?.toLowerCase();
  if (
    target.customClaims?.superAdmin === true ||
    (targetEmail && SUPERADMIN_EMAILS.has(targetEmail))
  ) {
    throw new HttpsError(
      "failed-precondition",
      "Superadmin accounts cannot be changed as team members.",
    );
  }

  const previousClaims = target.customClaims || {};
  const nextClaims = { ...previousClaims };
  delete nextClaims.superAdmin;
  const roleRef = firestore.collection("adminRoles").doc(uid);
  const profileRef = firestore.collection("users").doc(uid);
  const previousRole = await roleRef.get();
  const previousProfile = await profileRef.get();
  const version = (previousRole.data()?.version || 0) + 1;
  if (hasAnyPermission) {
    nextClaims.teamMember = true;
    nextClaims.teamPermissions = permissions;
  } else {
    delete nextClaims.teamMember;
    delete nextClaims.teamPermissions;
  }
  nextClaims.adminRoleVersion = version;

  try {
    await auth.setCustomUserClaims(uid, nextClaims);
    const batch = firestore.batch();
    if (hasAnyPermission) {
      batch.set(roleRef, { role: "team_member", version, permissions });
      batch.set(
        profileRef,
        { adminPermissions: permissions, isTeamMember: true },
        { merge: true },
      );
    } else {
      batch.set(roleRef, { role: "none", version });
      batch.set(
        profileRef,
        {
          adminPermissions: FieldValue.delete(),
          isTeamMember: FieldValue.delete(),
        },
        { merge: true },
      );
    }
    await batch.commit();
  } catch (error) {
    console.error("Could not update team member access:", error);
    try {
      await auth.setCustomUserClaims(uid, previousClaims);
    } catch (rollbackError) {
      console.error("Could not roll back team member claims:", rollbackError);
    }
    try {
      const rollback = firestore.batch();
      if (previousRole.exists) {
        rollback.set(roleRef, previousRole.data());
      } else {
        rollback.delete(roleRef);
      }
      if (previousProfile.exists) {
        rollback.set(profileRef, previousProfile.data());
      } else {
        rollback.delete(profileRef);
      }
      await rollback.commit();
    } catch (rollbackError) {
      console.error("Could not roll back team member records:", rollbackError);
    }
    throw new HttpsError(
      "internal",
      "Could not safely update team member access.",
    );
  }

  let auditRecorded = true;
  try {
    await writeAdminActivity(identity, {
      operation: "update",
      targetPath: `users/${uid}`,
      changedFields: ["adminPermissions", "isTeamMember"],
    });
  } catch (error) {
    console.error("Could not record team permission change:", error);
    auditRecorded = false;
  }

  return { teamMember: hasAnyPermission, permissions, auditRecorded };
});

exports.recordAdminActivity = onCall(async (request) => {
  const identity = await requireCurrentAdmin(request);
  const eventId = await writeAdminActivity(identity, request.data || {});
  return { eventId };
});

exports.startAdminSession = onCall(async (request) => {
  const identity = await requireCurrentAdmin(request);
  const suppliedId = request.data?.sessionId;
  const previousRef =
    isValidSessionId(suppliedId)
      ? firestore.collection("adminSessions").doc(suppliedId)
      : null;
  const sessionRef = firestore.collection("adminSessions").doc();
  const presenceRef = firestore
    .collection("adminActivityPresence")
    .doc(identity.uid);
  const now = Timestamp.now();

  const sessionId = await firestore.runTransaction(async (transaction) => {
    const [previous, presence] = await Promise.all([
      previousRef ? transaction.get(previousRef) : Promise.resolve(null),
      transaction.get(presenceRef),
    ]);

    if (previous?.exists && previous.data().uid === identity.uid) {
      const priorData = previous.data();
      const lastHeartbeatMs = priorData.lastHeartbeatAt?.toMillis?.() ?? 0;
      if (
        priorData.endedAt == null &&
        priorData.roleVersion === identity.roleVersion &&
        now.toMillis() - lastHeartbeatMs <= ADMIN_SESSION_STALE_MS
      ) {
        return previousRef.id;
      }

      if (priorData.endedAt == null) {
        const roleChanged = priorData.roleVersion !== identity.roleVersion;
        transaction.update(previousRef, {
          endedAt: roleChanged
            ? now
            : Timestamp.fromMillis(lastHeartbeatMs || now.toMillis()),
          endReason: roleChanged ? "role_changed" : "connection_lost",
          endTimeEstimated: true,
        });
      }
    }

    transaction.create(sessionRef, {
      uid: identity.uid,
      email: request.auth.token.email || "",
      displayName: request.auth.token.name || "",
      role: identity.role,
      roleVersion: identity.roleVersion,
      startedAt: now,
      lastHeartbeatAt: now,
      lastHeartbeatActive: true,
      endedAt: null,
      endReason: null,
      endTimeEstimated: false,
      activeSeconds: 0,
    });

    const presenceData = presence.data();
    const previousActiveMs = presenceData?.lastActiveAt?.toMillis?.() ?? 0;
    if (now.toMillis() - previousActiveMs > ADMIN_SESSION_STALE_MS) {
      transaction.set(
        presenceRef,
        {
          uid: identity.uid,
          lastActiveAt: now,
          lastSessionId: sessionRef.id,
          updatedAt: now,
        },
        { merge: true },
      );
    }
    return sessionRef.id;
  });

  return { sessionId };
});

exports.heartbeatAdminSession = onCall(async (request) => {
  const identity = await requireCurrentAdmin(request);
  const sessionId = request.data?.sessionId;
  if (!isValidSessionId(sessionId)) {
    throw new HttpsError("invalid-argument", "A valid session ID is required.");
  }

  const isActive = request.data?.active === true;
  const sessionRef = firestore.collection("adminSessions").doc(sessionId);
  const presenceRef = firestore
    .collection("adminActivityPresence")
    .doc(identity.uid);
  const now = Timestamp.now();

  return firestore.runTransaction(async (transaction) => {
    const [session, presence] = await Promise.all([
      transaction.get(sessionRef),
      transaction.get(presenceRef),
    ]);
    if (!session.exists || session.data().uid !== identity.uid) {
      throw new HttpsError("permission-denied", "This is not your admin session.");
    }
    const sessionData = session.data();
    if (sessionData.endedAt != null) {
      throw new HttpsError("failed-precondition", "This session has ended.");
    }
    if (sessionData.roleVersion !== identity.roleVersion) {
      throw new HttpsError("permission-denied", "Admin access has changed.");
    }

    const lastHeartbeatMs =
      sessionData.lastHeartbeatAt?.toMillis?.() ?? now.toMillis();
    const heartbeatGapMs = now.toMillis() - lastHeartbeatMs;
    if (heartbeatGapMs < MIN_HEARTBEAT_INTERVAL_MS) {
      return { accepted: false, activeSeconds: sessionData.activeSeconds || 0 };
    }

    const updates = {
      lastHeartbeatAt: now,
      lastHeartbeatActive: isActive,
    };
    let creditedSeconds = 0;
    let sessionCreditedSeconds = 0;
    const presenceData = presence.data();
    const lastActiveMs = presenceData?.lastActiveAt?.toMillis?.() ?? 0;

    if (isActive) {
      const dailyEntries = lastActiveMs
        ? splitActiveSecondsByDay(lastActiveMs, now.toMillis())
        : [];
      creditedSeconds = dailyEntries.reduce(
        (total, entry) => total + entry.seconds,
        0,
      );
      if (presenceData?.lastSessionId === sessionId) {
        sessionCreditedSeconds = creditedSeconds;
      }

      for (const entry of dailyEntries) {
        const dailyRef = firestore
          .collection("adminDailyActivity")
          .doc(`${identity.uid}_${entry.dayKey}`);
        transaction.set(
          dailyRef,
          {
            uid: identity.uid,
            dayKey: entry.dayKey,
            activeSeconds: FieldValue.increment(entry.seconds),
            updatedAt: now,
          },
          { merge: true },
        );
      }
      transaction.set(
        presenceRef,
        {
          uid: identity.uid,
          lastActiveAt: now,
          lastSessionId: sessionId,
          updatedAt: now,
        },
        { merge: true },
      );
    }

    if (sessionCreditedSeconds > 0) {
      updates.activeSeconds = FieldValue.increment(sessionCreditedSeconds);
    }
    transaction.update(sessionRef, updates);
    return {
      accepted: true,
      creditedSeconds,
      activeSeconds:
        (sessionData.activeSeconds || 0) + sessionCreditedSeconds,
    };
  });
});

exports.endAdminSession = onCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to close the session.");
  }
  const sessionId = request.data?.sessionId;
  if (!isValidSessionId(sessionId)) {
    throw new HttpsError("invalid-argument", "A valid session ID is required.");
  }
  const endReason = request.data?.reason || "logout";
  if (!["logout", "access_revoked"].includes(endReason)) {
    throw new HttpsError("invalid-argument", "The session end reason is invalid.");
  }

  const sessionRef = firestore.collection("adminSessions").doc(sessionId);
  const now = Timestamp.now();
  return firestore.runTransaction(async (transaction) => {
    const session = await transaction.get(sessionRef);
    if (!session.exists || session.data().uid !== request.auth.uid) {
      throw new HttpsError("permission-denied", "This is not your admin session.");
    }
    if (session.data().endedAt == null) {
      transaction.update(sessionRef, {
        endedAt: now,
        endReason,
        endTimeEstimated: false,
        lastHeartbeatActive: false,
      });
    }
    return { ended: true };
  });
});

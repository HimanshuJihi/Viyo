const fs = require("node:fs");
const path = require("node:path");
const { after, before, beforeEach, test } = require("node:test");
const {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} = require("@firebase/rules-unit-testing");
const { doc, getDoc, setDoc, updateDoc } = require("firebase/firestore");

let testEnv;

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId: "demo-viyou",
    firestore: {
      rules: fs.readFileSync(
        path.resolve(__dirname, "../../firestore.rules"),
        "utf8",
      ),
    },
  });
});

after(async () => {
  await testEnv.cleanup();
});

beforeEach(async () => {
  await testEnv.clearFirestore();
  await testEnv.withSecurityRulesDisabled(async (context) => {
    const db = context.firestore();
    await setDoc(doc(db, "users/team-user"), {
      name: "Team member",
      adminPermissions: { canAccessPromotions: true },
      isTeamMember: true,
    });
    await setDoc(doc(db, "adminRoles/team-user"), {
      role: "team_member",
      version: 3,
      permissions: { canAccessPromotions: true },
    });
    await setDoc(doc(db, "adminRoles/super-user"), {
      role: "superadmin",
      version: 5,
    });
    await setDoc(doc(db, "settings/platform"), { maintenance: false });
    await setDoc(doc(db, "adminSessions/session-one"), {
      uid: "team-user",
      endedAt: null,
    });
    await setDoc(doc(db, "adminDailyActivity/team-user_2026-12-12"), {
      uid: "team-user",
      dayKey: "2026-12-12",
      activeSeconds: 60,
    });
    await setDoc(doc(db, "adminActivityPresence/team-user"), {
      uid: "team-user",
    });
    await setDoc(doc(db, "adminActivityEvents/event-one"), {
      actorUid: "team-user",
      operation: "update",
    });
    await setDoc(doc(db, "promotions/promotion"), {
      uid: "creator",
      status: "approved",
      promoFrequency: 1,
    });
  });
});

test("users cannot edit their own admin role fields", async () => {
  const db = testEnv.authenticatedContext("team-user").firestore();

  await assertSucceeds(
    updateDoc(doc(db, "users/team-user"), { name: "Updated name" }),
  );
  await assertFails(
    updateDoc(doc(db, "users/team-user"), {
      adminPermissions: { canAccessUsers: true },
    }),
  );
  await assertFails(
    updateDoc(doc(db, "users/team-user"), { isTeamMember: false }),
  );
});

test("current superadmin claims can write protected settings", async () => {
  const db = testEnv
    .authenticatedContext("super-user", {
      superAdmin: true,
      adminRoleVersion: 5,
    })
    .firestore();

  await assertSucceeds(
    updateDoc(doc(db, "settings/platform"), { maintenance: true }),
  );
});

test("stale superadmin claims lose protected access", async () => {
  const db = testEnv
    .authenticatedContext("super-user", {
      superAdmin: true,
      adminRoleVersion: 4,
    })
    .firestore();

  await assertFails(
    updateDoc(doc(db, "settings/platform"), { maintenance: true }),
  );
});

test("team permissions are limited and role records stay private", async () => {
  const db = testEnv
    .authenticatedContext("team-user", {
      teamMember: true,
      teamPermissions: { canAccessPromotions: true },
      adminRoleVersion: 3,
    })
    .firestore();

  await assertSucceeds(
    updateDoc(doc(db, "promotions/promotion"), { promoFrequency: 2 }),
  );
  await assertFails(
    updateDoc(doc(db, "settings/platform"), { maintenance: true }),
  );
  await assertFails(setDoc(doc(db, "adminRoles/another-user"), { role: "superadmin" }));
});

test("stale team claims cannot use revoked permissions", async () => {
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(), "adminRoles/team-user"), {
      role: "team_member",
      version: 4,
      permissions: {},
    });
  });

  const db = testEnv
    .authenticatedContext("team-user", {
      teamMember: true,
      teamPermissions: { canAccessPromotions: true },
      adminRoleVersion: 3,
    })
    .firestore();

  await assertFails(
    updateDoc(doc(db, "promotions/promotion"), { promoFrequency: 2 }),
  );
});

test("activity data is readable only by superadmins and never client-writable", async () => {
  const memberDb = testEnv
    .authenticatedContext("team-user", {
      teamMember: true,
      teamPermissions: { canAccessUsers: true },
      adminRoleVersion: 3,
    })
    .firestore();
  const adminDb = testEnv
    .authenticatedContext("super-user", {
      superAdmin: true,
      adminRoleVersion: 5,
    })
    .firestore();

  await assertFails(getDoc(doc(memberDb, "adminSessions/session-one")));
  await assertFails(
    getDoc(doc(memberDb, "adminDailyActivity/team-user_2026-12-12")),
  );
  await assertFails(
    setDoc(doc(memberDb, "adminSessions/forged-session"), {
      uid: "team-user",
      activeSeconds: 999999,
    }),
  );
  await assertFails(getDoc(doc(memberDb, "adminActivityPresence/team-user")));
  await assertFails(getDoc(doc(memberDb, "adminActivityEvents/event-one")));
  await assertSucceeds(getDoc(doc(adminDb, "adminSessions/session-one")));
  await assertSucceeds(
    getDoc(doc(adminDb, "adminDailyActivity/team-user_2026-12-12")),
  );
  await assertSucceeds(getDoc(doc(adminDb, "adminActivityEvents/event-one")));
  await assertFails(
    setDoc(doc(memberDb, "adminActivityEvents/forged-event"), {
      actorUid: "team-user",
    }),
  );
});

import { doc, getDoc } from "https://www.gstatic.com/firebasejs/10.8.0/firebase-firestore.js";

const creatorProfileCache = new Map();
const creatorProfileRequests = new Map();
const creatorProfileVersions = new Map();
const defaultAvatar = "logo.png";

function normalizePhotoURL(photoURL) {
    if (typeof photoURL !== "string") return "";
    const normalized = photoURL.trim();
    return normalized && normalized !== "null" && normalized !== "undefined" ? normalized : "";
}

export async function getCreatorProfile(db, uid) {
    const creatorUid = String(uid || "").trim();
    if (!creatorUid) return null;
    if (creatorProfileCache.has(creatorUid)) return creatorProfileCache.get(creatorUid);
    if (creatorProfileRequests.has(creatorUid)) return creatorProfileRequests.get(creatorUid);

    let request;
    request = getDoc(doc(db, "users", creatorUid))
        .then(snapshot => {
            const profile = snapshot.exists() ? snapshot.data() : null;
            if (creatorProfileRequests.get(creatorUid) === request) {
                creatorProfileCache.set(creatorUid, profile);
            }
            return profile;
        })
        .finally(() => {
            if (creatorProfileRequests.get(creatorUid) === request) {
                creatorProfileRequests.delete(creatorUid);
            }
        });
    creatorProfileRequests.set(creatorUid, request);
    return request;
}

export function updateCreatorPhotoCache(uid, photoURL) {
    const creatorUid = String(uid || "").trim();
    if (!creatorUid) return;
    creatorProfileRequests.delete(creatorUid);
    creatorProfileVersions.set(creatorUid, (creatorProfileVersions.get(creatorUid) || 0) + 1);
    const profile = creatorProfileCache.get(creatorUid);
    creatorProfileCache.set(creatorUid, {
        ...(profile || {}),
        photoURL: normalizePhotoURL(photoURL)
    });
}

export function bindCreatorAvatar(db, image, uid, fallbackPhoto = defaultAvatar) {
    if (!image) return;
    const creatorUid = String(uid || "").trim();
    const fallback = normalizePhotoURL(fallbackPhoto) || defaultAvatar;
    image.dataset.creatorUid = creatorUid;
    image.onerror = () => {
        image.onerror = null;
        image.src = defaultAvatar;
    };
    image.src = fallback;
    if (!creatorUid) return;

    const requestVersion = creatorProfileVersions.get(creatorUid) || 0;
    getCreatorProfile(db, creatorUid)
        .then(profile => {
            if (image.dataset.creatorUid !== creatorUid) return;
            const profileVersion = creatorProfileVersions.get(creatorUid) || 0;
            const currentProfile = profileVersion === requestVersion
                ? profile
                : creatorProfileCache.get(creatorUid);
            const currentPhoto = normalizePhotoURL(currentProfile?.photoURL);
            if (currentPhoto) image.src = currentPhoto;
        })
        .catch(error => {
            console.warn(`Unable to load current profile photo for creator ${creatorUid}:`, error.message);
        });
}

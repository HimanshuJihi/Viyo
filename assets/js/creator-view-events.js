import { addDoc, collection, serverTimestamp } from "https://www.gstatic.com/firebasejs/10.8.0/firebase-firestore.js";

export async function recordCreatorViewEvent(db, creatorUid, contentId, contentType) {
    if (!creatorUid) return;
    await addDoc(collection(db, "creatorViewEvents"), {
        creatorUid,
        contentId,
        contentType,
        viewedAt: serverTimestamp()
    });
}

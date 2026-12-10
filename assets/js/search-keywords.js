function searchTokens(values) {
    const tokens = new Set();
    const pending = [...values].reverse();
    while (pending.length && tokens.size < 80) {
        const value = pending.pop();
        if (Array.isArray(value)) {
            for (let index = Math.min(value.length, 80) - 1; index >= 0; index--) pending.push(value[index]);
            continue;
        }
        if (value === null || value === undefined) continue;
        const text = String(value).normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase();
        for (const match of text.matchAll(/[\p{L}\p{N}_]+/gu)) {
            tokens.add(match[0]);
            if (tokens.size >= 80) break;
        }
    }
    return [...tokens];
}

export function buildSearchKeywords(...values) {
    const keywords = new Set();
    for (const token of searchTokens(values)) {
        const maxLength = Math.min(token.length, 32);
        for (let length = 2; length <= maxLength; length++) {
            const prefix = token.slice(0, length);
            keywords.add(prefix);
            if (length === maxLength) {
                for (let index = 0; index < prefix.length; index++) {
                    const typoVariant = prefix.slice(0, index) + prefix.slice(index + 1);
                    if (typoVariant.length >= 2) keywords.add(typoVariant);
                }
            }
            if (keywords.size >= 512) return [...keywords].slice(0, 512);
        }
    }
    return [...keywords].slice(0, 512);
}

export function tokenizeSearchText(value) {
    return searchTokens([value]);
}

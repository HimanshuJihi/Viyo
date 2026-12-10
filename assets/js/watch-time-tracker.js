export function createPlaybackWatchTimeTracker(mediaElement, recordSeconds, isEligible = () => true) {
    let previousTime = Number(mediaElement.currentTime) || 0;
    let pendingSeconds = 0;
    let isFlushing = false;
    let forceFlushRequested = false;
    let stopped = false;

    const flush = async (force = false) => {
        forceFlushRequested = forceFlushRequested || force;
        if (isFlushing || pendingSeconds < 1 || (!forceFlushRequested && pendingSeconds < 10)) return;

        const seconds = Math.floor(pendingSeconds);
        pendingSeconds -= seconds;
        forceFlushRequested = false;
        isFlushing = true;
        let succeeded = false;
        try {
            await recordSeconds(seconds);
            succeeded = true;
        } catch (error) {
            pendingSeconds += seconds;
            console.error('Unable to record audience playback time:', error);
        } finally {
            isFlushing = false;
            if (succeeded && (pendingSeconds >= 10 || forceFlushRequested)) flush(forceFlushRequested);
        }
    };

    const resetPosition = () => {
        previousTime = Number(mediaElement.currentTime) || 0;
    };

    const onTimeUpdate = () => {
        const currentTime = Number(mediaElement.currentTime) || 0;
        const elapsed = currentTime - previousTime;
        previousTime = currentTime;
        if (stopped || mediaElement.paused || mediaElement.seeking || document.hidden ||
            !isEligible() || elapsed <= 0 || elapsed > 5) return;

        pendingSeconds += elapsed;
        if (pendingSeconds >= 10) flush();
    };

    const onPause = () => {
        resetPosition();
        flush(true);
    };

    const onVisibilityChange = () => {
        resetPosition();
        if (document.hidden) flush(true);
    };

    mediaElement.addEventListener('timeupdate', onTimeUpdate);
    mediaElement.addEventListener('seeking', resetPosition);
    mediaElement.addEventListener('play', resetPosition);
    mediaElement.addEventListener('pause', onPause);
    mediaElement.addEventListener('ended', onPause);
    document.addEventListener('visibilitychange', onVisibilityChange);
    window.addEventListener('pagehide', onPause);

    return {
        stop() {
            if (stopped) return;
            stopped = true;
            mediaElement.removeEventListener('timeupdate', onTimeUpdate);
            mediaElement.removeEventListener('seeking', resetPosition);
            mediaElement.removeEventListener('play', resetPosition);
            mediaElement.removeEventListener('pause', onPause);
            mediaElement.removeEventListener('ended', onPause);
            document.removeEventListener('visibilitychange', onVisibilityChange);
            window.removeEventListener('pagehide', onPause);
            flush(true);
        }
    };
}

export function createActiveWatchTimeTracker(isEligible, recordSeconds) {
    let previousTime = Date.now();
    let pendingSeconds = 0;
    let stopped = false;
    let isFlushing = false;
    let forceFlushRequested = false;

    const flush = async (force = false) => {
        forceFlushRequested = forceFlushRequested || force;
        if (isFlushing || pendingSeconds < 1 || (!forceFlushRequested && pendingSeconds < 10)) return;

        const seconds = Math.floor(pendingSeconds);
        pendingSeconds -= seconds;
        forceFlushRequested = false;
        isFlushing = true;
        let succeeded = false;
        try {
            await recordSeconds(seconds);
            succeeded = true;
        } catch (error) {
            pendingSeconds += seconds;
            console.error('Unable to record audience reading time:', error);
        } finally {
            isFlushing = false;
            if (succeeded && (pendingSeconds >= 10 || forceFlushRequested)) flush(forceFlushRequested);
        }
    };

    const sample = (force = false) => {
        const now = Date.now();
        const elapsed = (now - previousTime) / 1000;
        previousTime = now;
        if (!stopped && isEligible() && elapsed > 0 && elapsed <= 3) {
            pendingSeconds += elapsed;
        }
        flush(force || pendingSeconds >= 10);
    };

    const timer = window.setInterval(() => sample(), 1000);
    const onVisibilityChange = () => sample(document.hidden);
    const onPageHide = () => sample(true);
    document.addEventListener('visibilitychange', onVisibilityChange);
    window.addEventListener('pagehide', onPageHide);

    return {
        stop() {
            if (stopped) return;
            sample(true);
            stopped = true;
            window.clearInterval(timer);
            document.removeEventListener('visibilitychange', onVisibilityChange);
            window.removeEventListener('pagehide', onPageHide);
            flush(true);
        }
    };
}

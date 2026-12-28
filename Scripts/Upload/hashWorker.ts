// HTTP intranet pages may not expose Web Crypto. Keep the fallback off the UI thread.
declare function importScripts(url: string): void;
declare function sha256(bytes: ArrayBuffer): string;

importScripts("../vendor/js-sha256/sha256.min.js");
self.onmessage = (event: MessageEvent<ArrayBuffer>) => {
    self.postMessage(sha256(event.data));
};

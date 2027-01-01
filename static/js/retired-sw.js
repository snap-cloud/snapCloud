/*global self*/
// Served in place of sw.js for the old Snap! versions that used to live at
// /versions/vNN/ (see nginx.conf.d/snap-ide.conf). Those versions moved to
// https://versions.snap.berkeley.edu. Their service workers answer from a
// cache and never ask the server, so visitors would stay on the old copy
// here. This worker replaces the old one and unregisters itself; the next
// page load reaches the server and follows the redirect.
//
// It does not reload open tabs: one of them may hold unsaved work.
self.addEventListener('install', function () {
    self.skipWaiting();
});

self.addEventListener('activate', function (event) {
    event.waitUntil(self.registration.unregister());
});

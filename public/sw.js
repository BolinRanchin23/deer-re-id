self.addEventListener('push', event => {
  let payload = {};
  try { payload = event.data ? event.data.json() : {}; } catch (_) { payload = {}; }
  const title = typeof payload.title === 'string' ? payload.title : 'Hog alert';
  const options = {
    body: typeof payload.body === 'string' ? payload.body : 'A camera detected a hog.',
    tag: typeof payload.tag === 'string' ? payload.tag : 'hog-alert',
    data: {url: payload.url === '/#hogs' ? payload.url : '/#hogs'},
    icon: '/icons/deerid-192.png',
    badge: '/icons/deerid-192.png'
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', event => {
  event.notification.close();
  const destination = '/#hogs';
  event.waitUntil(clients.matchAll({type: 'window', includeUncontrolled: true}).then(windows => {
    for (const client of windows) {
      if ('focus' in client) { client.navigate(destination); return client.focus(); }
    }
    return clients.openWindow ? clients.openWindow(destination) : undefined;
  }));
});

# Vesta — Privacy Policy

_Last updated: 8 December 2026_

Vesta is a native iOS client for a **self-hosted hestia home server**. It is not a
cloud service and has no backend of its own.

## What Vesta collects

**Nothing.** Vesta does not collect, transmit, or sell any personal data, and it
contains no analytics, advertising, or third-party tracking SDKs.

## What Vesta stores on your device

All of the following is kept **only on your device** and is never sent to the
developer or to any third party:

- **The server address** you enter, so the app can reconnect (stored in the app's
  local settings).
- **A sign-in token** for your server, kept securely in the iOS Keychain.
- **Signed-out tokens awaiting revocation.** When you sign out and your server
  can't confirm the sign-out yet, Vesta keeps that token, with the address of
  the server it belongs to, in the device-only iOS Keychain (at most 8 of them).
  It retries the sign-out with that server only, and deletes the token once the
  server confirms or rejects it.
- **Your preferences** (language, temperature unit, and whether alarm
  notifications are on, with a random installation id and a one-way
  fingerprint of the push registration).

## Where your data goes

Vesta communicates **only** with the hestia server whose address you provide. Your
home data (devices, rooms, temperatures, etc.) lives on that server, which you or
the person who set it up control. Vesta sends commands to, and reads status from,
that server and nowhere else. If you turn on alarm notifications, iOS also
registers this iPhone with Apple's push service so your server can send alerts
(see **Alarm notifications** below).

## Signing in with a QR code

If your hestia server offers QR sign-in, Vesta can use the camera to scan the
sign-in code your server shows in its web interface. The camera frames are read
**only on your device** and are not saved or uploaded. Before contacting a
server Vesta hasn't used before, it shows you the address from the code and
asks you to confirm. Only the code is then sent, and only to that server. The
resulting sign-in token is kept in the device-only iOS Keychain.

## Budget and device pairing

On a supported server, Vesta can enroll this iPhone for budget access. An owner
who can view the budget and has no receipt permission can enroll the same way.
Paper capture can also use a device token from legacy pairing.

- **Device pairing.** Vesta sends your sign-in token, a generated device name,
  and the previous device token if available to your paired hestia server to
  exchange for a scoped device token. A budget-only owner enrolls for budget
  reads only. Vesta keeps the device token, the account and ledger identifiers,
  its permissions, and any pending rotation or revocation records in the
  device-only iOS Keychain. The exchange goes only to that paired server.
- **Budget.** When native Budget is available, Vesta reads the month’s totals,
  categories, and transactions from the paired hestia server. Those reads go
  only to that server.

## Receipts (optional)

If your hestia server has receipts turned on, an account with receipt access can
add a paper receipt from Vesta. Receipt review uses the exchanged device token
from the pairing above. Paper capture can also use a device token that an earlier
version of Vesta saved from a pairing code or password sign-in. That traffic goes
only to the paired server.

- **Receipt review.** Vesta can list receipts that need action, open one
  receipt, and confirm an import, including a link to a transaction the server
  already has. That traffic uses the device token and goes only to the paired
  hestia server.
- **Camera and photos.** Vesta asks for camera access only to scan a receipt (or
  you can pick a photo you already have). The image is used **only on your
  device** to read the text, and is then discarded — it is not saved by Vesta
  and is **never uploaded**, to your server or anywhere else.
- **Text recognition happens on your iPhone** (Apple's Vision framework). No
  cloud OCR service is used.
- **Card numbers are removed before sending.** Payment-card numbers and
  terminal card data are replaced with `[REDACTED]` on the device.
- **What is sent, and to whom.** Only the receipt text you reviewed (shop, date,
  items, prices, totals, payment method) is sent — **only to your own hestia
  server** — and, if you choose, linked to a transaction your server already
  has. This is household spending data; it is stored and retained by your server
  under its own policy, not by Vesta.

## Away alarm (optional)

If your hestia server grants your account presence reporting, you can turn on
**Report when I’m away** in Settings. It is off until you turn it on.

- **Location stays on your iPhone.** Vesta asks for location access (While
  Using, then Always) and saves a home point you set with **Set home here**.
  The home point is kept **only on this device** (in the device-only iOS
  Keychain). It is never sent to your server or anyone else, never logged, and
  never shown as coordinates.
- **Only home or away is sent.** iOS watches a 150 m area around the home
  point (no continuous GPS). When you leave or return, when you open Vesta, and
  occasionally in the background, Vesta sends `home` or `away` with this
  iPhone's device token — **only to your own hestia server**. No coordinates
  are ever included.
  A missed delivery is retried while Vesta runs. The `home` or `away` itself
  is never stored.
- **Kept on this device only.** The switch, the account it belongs to,
  and the device token are kept in the device-only
  iOS Keychain, readable after the first unlock so a locked iPhone can still
  report. They are never synced to iCloud and never restored from a backup
  onto another iPhone, which has to turn the switch on again.
- **Enrolling.** Only while the switch is on does pairing this iPhone ask your
  server to add presence reporting to the device token. Your server then
  counts this iPhone when it decides whether the home is empty. Turning the
  switch off asks the server to remove it again.
- **Turning it off.** Turning the switch off or signing out stops location
  monitoring, deletes the home point, and sends nothing further. Unpairing this
  iPhone also stops monitoring and sending, but keeps the switch and the home
  point on this device, so reporting resumes when you pair again for the same
  account and your server adds presence reporting. If iOS can't save that this iPhone is unpaired, Vesta deletes the
  home point instead, and you set it again.

### Alarm notifications (optional)

If your account may view the alarm, you can turn on **Alarm notifications** in
Settings. It is off until you turn it on, and only then does Vesta ask iOS for
permission to show notifications.

- **The push token goes only to your hestia server.** With your permission,
  iOS gives Vesta an Apple Push Notification service (APNs) token. Vesta sends
  that token, a random installation id, and whether it is a development or
  production build **only to your own hestia server**. Vesta does not store the
  token; it keeps only a one-way fingerprint of it, so it can send a changed
  token again.
- **The APNs path.** When an alarm fires, your hestia server asks Apple's push
  service to deliver a generic alert ("Alarm: activity at home") to this
  iPhone. The alert names no sensor, room, or person. Apple's push service
  handles the delivery under Apple's privacy policy; the developer of Vesta
  never sees the token or the alert. Tapping the alert opens the alarm screen,
  which reads the details from your hestia server.
- **Turning it off.** Turning the switch off, unpairing this iPhone, or signing
  out unregisters this iPhone from push notifications right away, without
  waiting for your server, and asks your server to delete the registration. If
  your server can't be reached or refuses, the registration may stay there for
  a while; Apple then rejects alerts sent to it, and your server drops it the
  next time it tries. If your session merely expires, alarm notifications stay
  on until you sign out, unpair, turn the switch off, or another account signs
  in.

## Removing your data

Signing out clears the sign-in token and ends receipt access for that session.
If your server can't confirm the sign-out, the token stays in the Keychain's
pending sign-out list until a later retry succeeds.
Device credential records may remain in the Keychain for rotation recovery or
revocation. You can manage paired devices in your hestia server’s device list.
Deleting the app removes its local settings, but iOS can keep Keychain items.
The away-alarm switch and home point can therefore survive deletion and be used
again if you reinstall Vesta on the same device (iOS asks for location access
again). Turn the switch off or sign out before deleting the app to remove them.

## Contact

Questions about this policy: **mateusz@klatt.ie**

# The push module

Push notifications for a packaged web app, also with the app closed. The page gets a standard Web Push subscription, which its own push server sends to as it does to a browser: no Firebase project, no account, nothing of ours in between.

**Android** so far. On the other platforms the app is built the same and `support` says that there is none yet. [`docs/push-interface.md`](../../docs/push-interface.md) is the interface, the same for all five, and [ADR 0013](../../docs/adr/0013-push.md) the design.

## Use it

In `pagurus.json`:

```json
"modules": {
	"push": {"package": "pagurus_push", "path": "<pagurus>/modules/push", "config": {"channelName": "Your turn"}}
}
```

With `@pagurus/cli` from npm (0.3.0 or later), which has no modules in it, name the repository in the place of `path`: `"git": {"url": "https://github.com/wighawag/pagurus", "path": "modules/push", "ref": "@pagurus/cli@0.3.0"}`. The page needs `@pagurus/client` 0.3.0 or later.

In the page:

```js
import {pushRegistration} from '@pagurus/client';

const push = await pushRegistration(); // undefined in a browser: use the service worker's there
if (push && push.support.when !== 'none') {
	push.onClick(({url, data}) => url && goTo(url)); // a page of the app, also when the tap started it
	push.onPush(({notification}) => showInThePage(notification)); // the app is in front
	push.onChange(async ({oldSubscription}) => {
		showThePermissionAndSupportAgain();
		// throws when it could not: it comes again
		if (oldSubscription) await tellYourServer(oldSubscription, await push.pushManager.getSubscription());
	});

	button.onclick = async () => {
		const subscription = await push.pushManager.subscribe({userVisibleOnly: true, applicationServerKey});
		await registerWithYourServer(subscription.toJSON());
	};
}
```

- **Listen early**, at each start: a tapped notification's address comes to `onClick`, and nowhere else.
- **`onChange` with an `oldSubscription`**: the system gave the app a new address, so the server has to be told, or nothing arrives any more. It comes again until a listener has succeeded. When `getSubscription()` is then null, the user ended it in their push app, or removed the only one: leave it off.
- **With `@push-notification/client`**, `enable()` does not throw: look at the store's `error` after it, and throw. Give it the `senders` the old subscription had (in `list()`, under the SHA-256 of its endpoint), or every sender is accepted again. Only the account that is signed in can be registered again: another one notified on the same phone has to sign in and turn them on again.
- **The website's addresses are the app's.** Name the website with `canonicalURL` in `src/web-config.json` or `website` in `pagurus.json`. Then a message that leads to `https://game.example.com/room/7` opens `/room/7` in the app. One that leads to any other site only opens the app.
- **The icon** in the status bar is the `monochrome` one of the web manifest (a PNG, only its shape is drawn), else a bell.

## What the server sends

A Web Push message in `aes128gcm` (RFC 8291) with VAPID (RFC 8292). In the older `aesgcm` it arrives without what is needed to read it, and nothing is shown. Use `Urgency: high` for what should wake a sleeping phone, and a TTL of hours or days: with 0, a phone that is offline never gets it.

The text is `{"web_push": 8030, "notification": {...}}`, the older `{title, options}`, or plain text. Used: `title`, `body`, `navigate`, `tag` (replaces the one shown with the same tag), `renotify`, `silent`, `timestamp`, `data`. Not used: `icon`, `image`, `badge`, `actions`, `vibrate`. An image would have to be fetched from an address in the message.

**410 for a new address.** For some seconds after it was made, one or another of Google's machines answers 410 for an address that works (seen on an emulator, up to 8 seconds, most often for an app removed and installed again). A server that forgets a subscription at 410 should not do so for one it has just been given.

## On the phone

- **Who delivers**: the user's [UnifiedPush](https://unifiedpush.org/users/distributors/) app if they have one when the page subscribes, else Google Play services, spoken to directly. With several and no default, Android asks once which. With neither, `support.when` is `none` (`no-push-service`).
- **Permission**: asked by `subscribe()`, never before. Android 13 and later ask, twice at most; then only the phone's settings help, and `permission` is `denied`.
- **Closed, asleep, restarted, updated**: messages are shown, without starting the page.
- **Force-stopped** in the settings: nothing until the app is opened again. That is Android's rule.
- **Uninstalled, or `unsubscribe()`**: the server gets 410 (or 404) at the next message. (`unsubscribe()` without a network cannot tell Google: the message then comes to the phone, which cannot read it any more and drops it.)

## Security

- The app makes the keys and decrypts; Google or the push app see the size and the time. The private key is sealed by a key in the Android Keystore.
- A message that does not decrypt is dropped: only who was given the subscription can make one that does.
- The text is untrusted all the same: no field of it is opened or fetched, control and direction characters are taken out, and an address is only ever one of the app's page (`lib/src/address.dart`), checked again in `@pagurus/client`. A page must treat `data` as input.
- The activity a tap opens is not exported, so no other app can pretend that a notification was tapped.

## Tests

`flutter test` here (the module and its addresses), the Kotlin unit tests (`./gradlew :pagurus_push:testDebugUnitTest` in the `.pagurus/app/android` of an app built with the module; with the Nix shell also `--project-cache-dir=<a folder you can write>`), and `e2e/run.mjs`, which runs `examples/hello-push` on an emulator with real messages: refused, in front, in the background, closed, asleep, restarted, updated, force-stopped, unsubscribed, uninstalled, two apps, and a UnifiedPush app that comes and goes. `e2e/push-server.mjs` does it with [push-notification-server](https://github.com/wighawag/push-notification-server) and its client, for two accounts. The first runs on Android 12 and 17 emulators.

On a real phone, a Pixel 8a, by hand with `examples/hello-push` in a build slightly older than the release: messages came within seconds each time: with the app closed, with it in the background, and with the phone locked. Four sent over a night, with the phone in full Doze, did too.

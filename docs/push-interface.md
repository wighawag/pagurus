# The push interface, the same on five platforms

What `@pagurus/client` gives the page (`packages/pagurus-client/index.d.ts`), and how each platform answers it. Android is built (`modules/push`); the rest of the table says how the others would, so that nothing here is Android's only.

```ts
/** Undefined in a browser. In an app it always answers: without push it says so in `support`. */
export function pushRegistration(): Promise<PushRegistration | undefined>;

interface PushRegistration {
	/** Shaped like a service worker registration's: DOM types. */
	pushManager: {
		subscribe(options: {userVisibleOnly?: boolean; applicationServerKey: string | BufferSource}): Promise<PushSubscription>;
		getSubscription(): Promise<PushSubscription | null>;
		permissionState(): Promise<'granted' | 'denied' | 'prompt'>;
	};
	/** When messages arrive: with the app closed too, only while it runs, or never. The latest known. */
	readonly support: {when: 'closed' | 'running' | 'none'; reason?: PushReason; message?: string};
	/** As `Notification.permission`, the latest known. */
	readonly permission: 'granted' | 'denied' | 'default';
	/** A notification was tapped. One tapped before the page listened comes when it does. */
	onClick(listener: (click: {url?: string; data?: unknown; timestamp?: number}) => void): () => void;
	/** A message while the app is in front: the page shows it. With no listener, the system does. */
	onPush(listener: (push: {text: string; notification: PushedNotification}) => void): () => void;
	/** The subscription, the permission or the support changed outside the page. */
	onChange(listener: (change: PushChange) => void | Promise<void>): () => void;
}

type PushedNotification = {title: string; body?: string; tag?: string; silent?: boolean; url?: string; data?: unknown};

/** `oldSubscription`: the system replaced or ended it. Register the current one again. */
type PushChange = {oldSubscription?: PushSubscriptionJSON};

type PushReason =
	| 'not-in-this-app' // built without the module
	| 'not-on-this-platform' // pagurus has no push there yet
	| 'no-push-service' // the device has none
	| 'not-signed' // Apple, Windows: the build has no push right
	| 'failed'; // the module did not start: `message` says why
```

- **A subscription** has `endpoint`, `expirationTime`, `options`, `getKey()`, `toJSON()`, `unsubscribe()`. The endpoint is a standard Web Push one everywhere (RFC 8030, 8291 `aes128gcm`, 8292), so the push server needs nothing new.
- **`subscribe()`** asks for the permission, and nothing else does. It rejects with the browser's names: `NotAllowedError` (refused), `InvalidStateError` (already subscribed with another key), `NotSupportedError` (`support.when` is `none`), `AbortError` (the push service did not answer).
- **`getSubscription()`** answers null without the permission, as a browser ends a subscription when it is taken away. It comes back, the same one, with the permission; `onChange` tells the page of both when the app runs, and else it reads them at its start (Android ends an app whose permission is taken away). Meanwhile the server still has the address: what it sends is dropped, not kept for later.
- **One subscription for the app, not for an account**, as in a browser. Several accounts can be registered on it at the server. It lives on after a sign-out: a page that wants no more notifications for an account takes it off at the server.
- **A message is shown once.** `onPush` has it only when the app is in front and the page has a listener and tells it within a second. While the page loads, is frozen or busy, or when every listener fails at once, the system shows it. After that second the page leaves it alone. A listener that fails later has had it, and one that keeps the page busy for half a second or more may see the system show it too.
- **`url`** is on the app's own origin or absent. An address of the website is turned into the app's; one of any other origin is dropped, never opened.
- **`onChange` with `oldSubscription`** comes again at the next start until a listener has returned, or its promise has resolved, so a page that was offline does not lose it.
- **`timestamp`** of a click is the notification's: when it came, unless the message gives another.
- **Everything in a message is untrusted**: the text, the address and `data`.

## How each platform answers

| | Android | Linux | iPhone, iPad | Mac | Windows |
| --- | --- | --- | --- | --- | --- |
| `support` | `closed`; `none` (`no-push-service`) with neither Google Play services nor a UnifiedPush app | `closed` with a UnifiedPush service; else `running`, through the gateway | `closed`; `none` (`not-signed`) in an unsigned build | as on iPhone; `running` through the gateway when unsigned | `running` through the gateway; `closed` in a signed MSIX |
| `subscribe` | UnifiedPush: the user's app, else Google's service | UnifiedPush over D-Bus, else the gateway's connection | a device token from Apple, sealed by the gateway into an endpoint | as on iPhone | a channel from Microsoft, sealed by the gateway, else its connection |
| Keys, decryption | in the app, Kotlin | in the app, Dart | in the app and its Swift extension, shared by an App Group | as on iPhone | in the app, started by Windows |
| `permission` | asked from Android 13, twice at most; before, `granted` unless switched off | always `granted` | asked once | asked once | `granted` unless switched off |
| `onClick` | the notification's own (not exported) activity | the notification's action over D-Bus, which starts the app | the notification centre's delegate | as on iPhone | the notification's activation, which starts the app |
| `onPush` | the app is on the screen | the window has the focus | the delegate's "will present" | as on iPhone | the window has the focus |
| `onChange` | the push service gives a new address, or the UnifiedPush app is gone | the same, over D-Bus | the token differs at a start | as on iPhone | the channel differs at a start (it lasts 30 days) |
| `unsubscribe` | unregisters, keys deleted | the same | the app unregisters from Apple and deletes the keys. It rests on the first: an extension that cannot decrypt a message can only hide it with a right Apple grants on request ([`usernotifications.filtering`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.usernotifications.filtering)) | as on iPhone | closes the channel |

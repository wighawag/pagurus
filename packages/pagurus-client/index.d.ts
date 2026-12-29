export interface PagurusShell {
	platform: 'linux' | 'android' | 'macos' | 'windows' | 'ios' | string;
	token: string;
	origin: string;
	/** The first of android.appLinks, when this build has any. */
	appLink?: string;
}

export interface PagurusModuleState {
	package: string;
	status: 'starting' | 'running' | 'failed';
	error?: string;
	endpoints?: Record<string, string>;
	info?: Record<string, unknown>;
}

export interface PagurusManifest {
	pagurus: string;
	app: {id: string; name: string; version: string; webVersion: string};
	platform: string;
	origin: string;
	modules: Record<string, PagurusModuleState>;
}

export interface JsonRpcProvider {
	request(args: {method: string; params?: unknown[] | Record<string, unknown>}): Promise<any>;
	close?(): void;
}

export interface SystemBrowser {
	/** Open an http(s) URL in the user's browser. Rejects if it could not be opened. */
	open(url: string): Promise<void>;
	/**
	 * Be told of everything a page of this app's origin, open in the user's browser, POSTs to
	 * /__pagurus/return, and of every app link the app is opened with, as {type: 'app-link', url}.
	 * Untrusted: any program on the device can do either. After a reload of the page, the same one
	 * may come again.
	 */
	onReturn(listener: (message: unknown) => void): () => void;
	/** The origin of the app's website, when an address of it opens the app (android.appLinks). */
	returnOrigin?: string;
}

/** The user's own browser, e.g. for `createConnection({systemBrowser})` of @etherplay/connect. Undefined outside a shell. */
export function systemBrowser(): SystemBrowser | undefined;
export function shell(): PagurusShell | null;
export function manifest(): Promise<PagurusManifest>;
export function moduleEndpoint(moduleId: string, name: string): Promise<string>;
export function authHeaders(): Record<string, string>;
export function connectJsonRpc(wsUrl: string): Promise<JsonRpcProvider>;
export function httpJsonRpc(url: string): JsonRpcProvider;

export type PushSupportReason =
	/** the app was built without the push module */
	| 'not-in-this-app'
	/** pagurus has no push on this platform yet */
	| 'not-on-this-platform'
	/** the device has no push service (Android: neither Google Play services nor a UnifiedPush app) */
	| 'no-push-service'
	/** this build has no right to push (Apple, Windows) */
	| 'not-signed'
	/** the push module did not start */
	| 'failed';

/** What a message shows. Untrusted, `data` above all. */
export interface PushedNotification {
	title: string;
	body?: string;
	tag?: string;
	silent?: boolean;
	/** Where it leads, always on the page's own origin; absent when it leads nowhere in this app. */
	url?: string;
	data?: unknown;
}

export interface PushRegistration {
	/** As a service worker registration's (what asks for a whole one needs a cast). `subscribe()` is what asks for the permission. */
	readonly pushManager: PushManager;
	/** When messages arrive: with the app closed too, only while it runs, or never. The latest known. */
	readonly support: {when: 'closed' | 'running' | 'none'; reason?: PushSupportReason; message?: string};
	/** As `Notification.permission`. The latest known. */
	readonly permission: NotificationPermission;
	/**
	 * A notification was tapped: go to `url`. One tapped before the page listened
	 * comes when it does. The page's address is not changed for it. `timestamp` is
	 * the notification's: when it came, unless the message gives another.
	 */
	onClick(listener: (click: {url?: string; data?: unknown; timestamp?: number}) => void): () => void;
	/**
	 * A message while the app is in front, for the page to show. The system shows
	 * it when there is no listener, when they fail at once, and when the page is
	 * too busy to be told within a second. So show it first, then do the rest.
	 */
	onPush(listener: (push: {text: string; notification: PushedNotification}) => void): () => void;
	/**
	 * The support, the permission or the subscription changed by itself. With
	 * `oldSubscription`, the system replaced that one: register the one
	 * `getSubscription()` gives now with your server, or none when it is null (the
	 * user ended it). It comes again until a listener has returned, or its promise
	 * has resolved.
	 */
	onChange(listener: (change: {oldSubscription?: PushSubscriptionJSON}) => void | Promise<void>): () => void;
}

/**
 * Push notifications in the app, shaped like a browser's service worker
 * registration. Undefined in a browser. In an app it always answers, with
 * `support.when` `none` and the reason when there is no push.
 */
export function pushRegistration(): Promise<PushRegistration | undefined>;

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

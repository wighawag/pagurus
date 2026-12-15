export interface PagurusShell {
	platform: 'linux' | 'android' | 'macos' | 'windows' | 'ios' | string;
	token: string;
	origin: string;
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

export function shell(): PagurusShell | null;
export function manifest(): Promise<PagurusManifest>;
export function moduleEndpoint(moduleId: string, name: string): Promise<string>;
export function authHeaders(): Record<string, string>;
export function connectJsonRpc(wsUrl: string): Promise<JsonRpcProvider>;
export function httpJsonRpc(url: string): JsonRpcProvider;

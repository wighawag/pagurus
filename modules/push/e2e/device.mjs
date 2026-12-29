// An Android emulator and the page in the app's WebView, for run.mjs: adb, and
// the WebView's debugger over a forwarded port (webviewDebug is on by default).
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';

const run = promisify(execFile);
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function until(what, check, ms = 20_000) {
	const end = Date.now() + ms;
	let last;
	for (;;) {
		try {
			const got = await check();
			if (got) return got;
			last = got;
		} catch (e) {
			last = e;
		}
		if (Date.now() > end) throw new Error(`timeout: ${what} (last: ${last instanceof Error ? last.message : JSON.stringify(last)})`);
		await sleep(250);
	}
}

export function device(serial) {
	if (!/^emulator-\d+$/.test(serial ?? '')) throw new Error('SERIAL must be an emulator (emulator-5584): this test uninstalls and restarts');
	const adb = async (...args) => (await run('adb', ['-s', serial, ...args], {maxBuffer: 1 << 26})).stdout.trim();
	const sh = (command) => adb('shell', command);

	// (by name, or before Android 14 as a number)
	const isSummary = (r) => {
		const flags = /flags=(\S+)/.exec(r)?.[1] ?? '';
		return flags.includes('GROUP_SUMMARY') || (Number(flags) & 0x200) !== 0;
	};

	/** The notifications of an app, from the system's own list. */
	async function notifications(app, summaries = false) {
		const dump = await sh('dumpsys notification --noredact');
		const list = dump.slice(dump.indexOf('Notification List:'), dump.indexOf('\n  \n', dump.indexOf('Notification List:')) + 1 || undefined);
		return list.split('NotificationRecord(').slice(1).filter((r) => r.includes(`pkg=${app} `) && (summaries || !isSummary(r))).map((r) => ({
			title: /android\.title=String \((.*)\)/.exec(r)?.[1],
			text: /android\.text=String \((.*)\)/.exec(r)?.[1],
			tag: / tag=(\S+)/.exec(r)?.[1],
			channel: /channel=(\w+)/.exec(r)?.[1],
			silent: /mGroupAlertBehavior=1|groupAlertBehavior=1/i.test(r),
			color: /color=(0x\w+)/.exec(r)?.[1],
			icon: /icon=Icon\(typ=(\w+)/.exec(r)?.[1],
			group: /groupKey=(\S+)/.exec(r)?.[1],
		}));
	}

	/** What is on the screen, as an accessibility tool sees it. */
	const screen = async () => {
		// (it fails while something on the screen moves)
		return until('the screen stands still', () => sh('rm -f /sdcard/ui.xml; uiautomator dump /sdcard/ui.xml >/dev/null 2>&1; cat /sdcard/ui.xml'));
	};
	/** Taps what has this text, or at [x] on the same height. */
	async function tapText(pattern, x) {
		const node = await until(`"${pattern}" on the screen`, async () =>
			(await screen()).split('<node ').find((n) => pattern.test(/ text="([^"]*)"/.exec(n)?.[1] ?? '')));
		const [, x1, y1, x2, y2] = /bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"/.exec(node).map(Number);
		const at = `${x ?? (x1 + x2) >> 1} ${(y1 + y2) >> 1}`;
		// (a finger stays a moment: the notification shade ignores less)
		await sh(`input swipe ${at} ${at} 120`);
	}

	/** The app's page: evaluates an expression there. */
	async function page(app) {
		const pid = await until(`${app} runs`, () => sh(`pidof ${app}`).catch(() => ''));
		// (a port of its own: a connection kept to the last app would answer for this one)
		const port = await adb('forward', 'tcp:0', `localabstract:webview_devtools_remote_${pid}`);
		const ws = await until('the page', async () => {
			const targets = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
			const target = targets.find((t) => t.type === 'page' && t.url.startsWith('http://127.0.0.1'));
			if (!target) return;
			const socket = new WebSocket(target.webSocketDebuggerUrl);
			return new Promise((resolve, reject) => {
				socket.onopen = () => resolve(socket);
				socket.onerror = () => reject(new Error('the debugger refused'));
			});
		});
		let id = 0;
		const waiting = new Map();
		ws.onmessage = ({data}) => {
			const m = JSON.parse(data);
			waiting.get(m.id)?.(m);
			waiting.delete(m.id);
		};
		return {
			async eval(expression) {
				const m = await new Promise((resolve, reject) => {
					const n = ++id;
					waiting.set(n, resolve);
					setTimeout(() => reject(new Error(`the page does not answer: ${expression}`)), 45_000);
					ws.send(JSON.stringify({id: n, method: 'Runtime.evaluate', params: {expression, awaitPromise: true, returnByValue: true, userGesture: true}}));
				});
				const {result, exceptionDetails} = m.result;
				if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
				return result.value;
			},
			close() {
				ws.close();
				adb('forward', '--remove', `tcp:${port}`).catch(() => {});
			},
		};
	}

	return {
		adb, sh, notifications, screen, tapText, page,
		start: (app) => sh(`cmd statusbar collapse; monkey -p ${app} -c android.intent.category.LAUNCHER 1`),
		home: () => sh('input keyevent HOME'),
		front: async () => /topResumedActivity=.* ([\w.]+)\//.exec(await sh('dumpsys activity activities'))?.[1],
		running: async (app) => (await sh(`pidof ${app}`).catch(() => '')) !== '',
		/** As the system does to free memory. (Force-stop is something else: see run.mjs.) */
		async kill(app) {
			await sh('input keyevent HOME');
			await sleep(1000);
			await until(`${app} is closed`, async () => {
				await sh(`am kill ${app}`);
				return (await sh(`pidof ${app}`).catch(() => '')) === '';
			});
		},
		async tapNotification(title) {
			await sh('cmd statusbar expand-notifications');
			await sleep(1500);
			// beside the text, which the shade does not take for the notification;
			// again when the first tap only opened its group
			const text = new RegExp(`^${title}$`);
			await tapText(text, 600);
			await sleep(1500);
			if ((await screen()).split('<node ').some((n) => n.includes('systemui') && n.includes(` text="${title}"`))) await tapText(text, 600);
		},
		async reboot() {
			await adb('reboot');
			await sleep(5000);
			await adb('wait-for-device');
			await until('the device is up', async () => (await sh('getprop sys.boot_completed').catch(() => '')) === '1', 180_000);
			await sleep(5000);
			await sh('input keyevent 82');
		},
	};
}

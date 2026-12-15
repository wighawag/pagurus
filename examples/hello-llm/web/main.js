// The sample: list the models the module offers, download and load one, and
// ask it something through the OpenAI-compatible endpoint. With ?autorun=1
// (pagurus.json's startPath) it waits for the autoloaded model, asks the
// default prompt and logs `PAGURUS_LLM_RESULT {...}` for unattended runs.
const $ = (id) => document.getElementById(id);

if (!new URLSearchParams(location.search).has('pagurus') && !sessionStorage.getItem('pagurus_token')) {
	$('status').textContent = 'no shell: open this page in the pagurus app (examples/hello-llm/README.md)';
} else {
	main().catch((e) => {
		$('status').textContent = 'error: ' + e.message;
		console.log('PAGURUS_LLM_RESULT ' + JSON.stringify({ok: false, error: e.message}));
	});
}

async function main() {
	const pg = await import('/__pagurus/client.js');
	const admin = await pg.moduleEndpoint('llm', 'admin');
	const openai = await pg.moduleEndpoint('llm', 'openai');
	const call = async (url, body) => {
		const r = await fetch(url, {
			method: body ? 'POST' : 'GET',
			headers: {'content-type': 'application/json', ...pg.authHeaders()},
			body: body ? JSON.stringify(body) : undefined,
		});
		const json = await r.json();
		if (!r.ok) throw new Error(json.error?.message ?? `HTTP ${r.status}`);
		return json;
	};

	const {models} = await call(`${admin}/models`);
	for (const m of models) {
		const o = document.createElement('option');
		o.value = m.id;
		o.textContent = `${m.name} (${(m.sizeBytes / 1e9).toFixed(2)} GB${m.installed ? ', installed' : ''})`;
		$('model').append(o);
	}

	let status = {};
	const showStatus = (s) => {
		status = s;
		const pct = s.progress != null ? ` ${(s.progress * 100).toFixed(0)}%` : '';
		$('status').textContent = `model: ${s.state}${pct}${s.model ? ` (${s.model}${s.backend ? ' on ' + s.backend : ''})` : ''}${s.error ? ': ' + s.error : ''}`;
		$('ask').disabled = s.state !== 'ready';
		$('load').disabled = s.state === 'downloading' || s.state === 'loading';
		if (s.model) $('model').value = s.model;
	};
	const poll = async () => {
		showStatus(await call(`${admin}/status`));
		setTimeout(poll, status.state === 'downloading' || status.state === 'loading' ? 500 : 2000);
	};
	await poll();

	$('load').onclick = async () => showStatus(await call(`${admin}/load`, {model: $('model').value, backend: $('backend').value}));

	const ask = async () => {
		$('ask').disabled = true;
		$('reply').textContent = '…';
		const t = performance.now();
		const r = await call(`${openai}/chat/completions`, {
			model: status.model,
			max_tokens: 128,
			messages: [{role: 'user', content: $('prompt').value}],
		});
		const ms = performance.now() - t;
		const text = r.choices[0].message.content;
		$('reply').textContent = text;
		const tps = r.timings?.predicted_per_second;
		$('speed').textContent = `${(ms / 1000).toFixed(1)} s, ${r.usage.completion_tokens} tokens${tps ? `, decode ${tps.toFixed(1)} tok/s` : ''}`;
		$('ask').disabled = false;
		return {ms, text, usage: r.usage, timings: r.timings};
	};
	$('ask').onclick = () => ask().catch((e) => ($('reply').textContent = 'error: ' + e.message));

	if (new URLSearchParams(location.search).get('autorun') === '1') {
		while (status.state !== 'ready') {
			if (status.state === 'failed') throw new Error(status.error);
			await new Promise((r) => setTimeout(r, 500));
		}
		const result = await ask();
		console.log('PAGURUS_LLM_RESULT ' + JSON.stringify({ok: result.text.length > 0, platform: pg.shell().platform, model: status.model, backend: status.backend, ...result}));
	}
}

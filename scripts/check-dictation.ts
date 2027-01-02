// Forward a local TCP port to the iPad's 8080 with iproxy before running.
import assert from 'node:assert/strict';
import { setTimeout as wait } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

export async function checkDictation(port: number, durationMs: number): Promise<number> {
  async function request(path: string) {
    const response = await fetch('http://127.0.0.1:' + port + path, {
      headers: {'X-AirVoice-Control':'1'},
      method: path === '/health' ? 'GET' : 'POST',
      signal: AbortSignal.timeout(path === '/stop' ? 35000 : 5000),
      redirect: 'error'
    });
    const data = await response.json() as {
      enabled?: boolean; mode?: string; status: string; text?: string; error?: string;
    };
    assert(response.ok, path + ' ' + response.status + ' ' + (data.error || 'failed'));
    return data;
  }

  const health = await request('/health');
  assert.equal(health.enabled, true, 'Enable AirVoice7 before testing');
  assert.equal(health.mode, 'idle', 'Another session is active');
  assert.equal((await request('/start')).status, 'recording');
  let stopped = false;
  try {
    assert.equal((await request('/health')).mode, 'recording');
    console.log('Recording. Speak now.');
    await wait(durationMs);
    const result = await request('/stop');
    stopped = true;
    assert.equal(result.status, 'ok');
    assert(result.text && result.text.trim(), 'No speech returned');
    assert.equal((await request('/health')).mode, 'idle');
    return result.text.length;
  } finally {
    if (!stopped) await request('/cancel').catch(() => {});
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  assert(process.argv.includes('--record'), 'Use --record to capture 5 s and send to the configured ASR service');
  const chars = await checkDictation(Number(process.env.IOS_PORT || 8080), 5000);
  console.log('PASS. Transcribed characters:', chars);
}

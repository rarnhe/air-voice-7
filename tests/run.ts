import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { createServer } from 'node:http';
import { checkDictation } from '../scripts/check-dictation.ts';

async function main(): Promise<void> {
  const files = readdirSync('src', {recursive:true, encoding:'utf8'});
  assert(!files.some(file => /\.[jt]s$/i.test(file)));
  for (const file of ['scripts/package-ios.sh', 'src/daemon/Makefile', 'src/daemon/main.m']) {
    assert.doesNotMatch(readFileSync(file, 'utf8'), /JavaScriptCore|JSContext|JS_BUNDLE|bundle\.js/);
  }
  for (const file of readdirSync('src/tweak').filter(name => /\.[mh]$/.test(name))) {
    assert.doesNotMatch(readFileSync(join('src/tweak', file), 'utf8'),
      /AFSpeech(Token|Interpretation|Phrase)|didRecognizePhrases|AVDeliverPhrases/);
  }
  const flags = readFileSync('src/tweak/Makefile', 'utf8');
  assert.match(flags, /-fobjc-arc\b/);
  assert.doesNotMatch(flags, /-fno-objc-arc/);
  const manifest = JSON.parse(readFileSync('app.manifest.json', 'utf8'));
  assert.equal(manifest.displayName, 'Air Voice');
  assert.equal(manifest.bundleId, 'com.local.airvoice7');
  assert.equal(manifest.daemonName, 'airvoice7d');
  assert.equal(manifest.runtimeDir, '/var/mobile/Library/AirVoice7');
  const plist = readFileSync('src/Info.plist', 'utf8');
  assert.match(plist, /CFBundleDisplayName<\/key>\s*<string>Air Voice<\/string>/);
  assert.match(plist, /CFBundleExecutable<\/key>\s*<string>AirVoice7<\/string>/);
  assert.match(plist, /CFBundleIdentifier<\/key>\s*<string>com\.local\.airvoice7<\/string>/);
  assert.equal(manifest.name, 'AirVoice7');
  assert.equal(manifest.defaultPort, 8080);
  assert.equal(manifest.proxyPort, 8080);
  const listener = readFileSync('src/daemon/AVControlServer.m', 'utf8');
  assert(listener.includes('AVBindLoopback(server, APP_DEFAULT_PORT)'));
  assert.doesNotMatch(listener, /INADDR_ANY|OnLAN/);
  const icon = readFileSync('src/tweak/AVIconToggle.m', 'utf8');
  assert(icon.includes('IsAirVoiceEnabled() ? [NSString stringWithFormat:@"%d", APP_DEFAULT_PORT] : nil'));
  assert(icon.includes('setBadge:') && icon.includes('noteBadgeDidChange'));
  const hooks = readFileSync('src/tweak/Tweak.m', 'utf8');
  assert(hooks.includes('"badgeNumberOrString", (IMP)AirVoiceBadge'));
  assert(hooks.includes('if (IsTargetIcon(icon)) return AirVoicePortBadge();'));
  assert(readFileSync('src/main.m', 'utf8').includes('applicationIconBadgeNumber = nextState ? APP_DEFAULT_PORT : 0'));
  assert.equal(manifest.daemonLabel, 'com.airvoice7.daemon');
  for (const obsolete of ['assets', 'src/app', 'src/Resources']) assert(!existsSync(obsolete), obsolete);
  const top = readFileSync('src/Makefile', 'utf8');
  assert.match(top, /^SUBPROJECTS \+= tls audio daemon tweak$/m);
  assert.match(top, /^AirVoice7_RESOURCE_DIRS = \.\.\/Resources$/m);
  assert.match(top, /^AirVoice7_RESOURCE_FILES = Info\.plist$/m);
  const icons = readdirSync('Resources');
  for (const name of ['Icon-60@2x', 'Icon-76', 'Icon-76@2x', 'Icon-On-60@2x', 'Icon-On-76',
    'Icon-On-76@2x', 'Icon-Small-40', 'Icon-Small-40@2x', 'icon-off', 'icon-on']) {
    assert(icons.includes(name + '.png'), name);
  }
  const modules: Record<string, string[]> = {
    '.': ['main.m', 'AppRuntime.h', 'Info.plist'],
    tweak: ['Tweak.m', 'AVIconToggle.m', 'AVDictationHook.m', 'AVResult.m'],
    daemon: ['main.m', 'AVService.m', 'AVSound.m', 'AVDictationSession.m', 'AVSpeechRecognizer.m',
      'AVAssistant.m', 'AVTextProcessor.m', 'AVConfig.m', 'AVControlServer.m'],
    audio: ['AVAudioRecorder.m'],
    tls: ['AVHTTPClient.m'],
    shared: ['AVConstants.h', 'AVProtocol.h', 'AVIPC.m']
  };
  for (const [dir, names] of Object.entries(modules)) {
    const makefile = readFileSync(join('src', dir === 'shared' ? 'tweak' : dir, 'Makefile'), 'utf8');
    for (const name of names) {
      assert(files.includes(join(dir, name)), name);
      if (name.endsWith('.m')) assert(makefile.includes(name), name);
    }
  }
  const sound = readFileSync('src/daemon/AVSound.m', 'utf8');
  assert(!sound.includes('AVAudioSessionCategoryAmbient'));
  assert(sound.includes('prepareAudioSession:') && sound.includes('releaseIdleAudioSession'));
  const recorder = readFileSync('src/audio/AVAudioRecorder.m', 'utf8');
  const stop = recorder.slice(recorder.indexOf('- (NSData *)stopRecordingWithDurationMs:'), recorder.indexOf('- (void)cancelRecording'));
  assert(stop.includes('AudioQueueDispose') && !stop.includes('deactivateAudioSessionSafely'));
  let mode = 'idle';
  let empty = false;
  let cancels = 0;
  const server = createServer((req, res) => {
    if (req.url === '/start') mode = 'recording';
    if (req.url === '/stop') mode = 'idle';
    if (req.url === '/cancel') cancels++;
    res.end(JSON.stringify({enabled:true, mode, status:req.url === '/start' ? mode : 'ok', text:empty ? '' : '听写'}));
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  try {
    const addr = server.address();
    assert(addr && typeof addr === 'object');
    assert.equal(await checkDictation(addr.port, 1), 2);
    empty = true;
    await assert.rejects(checkDictation(addr.port, 1), /No speech/);
    assert.equal(cancels, 0);
  } finally {
    server.close();
  }
  if (process.platform !== 'win32') {
    const temp = mkdtempSync(join(tmpdir(), 'airvoice-'));
    try {
      const bin = join(temp, 'meter');
      execFileSync('cc', ['-std=c11', '-Wall', '-Werror', 'tests/audio-meter.c', '-lm', '-o', bin]);
      execFileSync(bin);
      console.log('[PASS] Native control routing, PCM level, duration and WAV validation');
    } finally {
      rmSync(temp, { recursive: true, force: true });
    }
  }

  console.log('\nNative packaging and diagnostic checks passed.');
}

main().catch(err => {
  console.error(err);
  process.exitCode = 1;
});

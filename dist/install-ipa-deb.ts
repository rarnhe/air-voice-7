import { spawn, spawnSync } from 'node:child_process';
import { closeSync, existsSync, openSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const dir = import.meta.dirname;
const tools = join(process.env.LOCALAPPDATA ?? '', 'Programs', 'libimobiledevice.1.2.1-r1122-win-x64');
const exe = (name: string) => join(tools, name + '.exe');
const ipa = join(dir, 'AirVoice7.ipa');
const deb = join(dir, 'com.local.airvoice7_1.0.0_iphoneos-arm.deb');

function output(file: string, args: string[]): string {
  const r = spawnSync(file, args, { encoding: 'utf8' });
  if (r.error) throw r.error;
  if (r.status !== 0) throw new Error(r.stderr || r.stdout || file + ' failed');
  return r.stdout + r.stderr;
}

function stripJsonTrailingCommas(input: string): string {
  let out = '';
  let inStr = false;
  let esc = false;
  for (let i = 0; i < input.length; i++) {
    const ch = input[i];
    if (inStr) {
      out += ch;
      if (esc) esc = false;
      else if (ch === '\\') esc = true;
      else if (ch === '"') inStr = false;
      continue;
    }
    if (ch === '"') {
      inStr = true;
      out += ch;
      continue;
    }
    if (ch === ',') {
      let j = i + 1;
      while (j < input.length && /\s/.test(input[j])) j++;
      if (j < input.length && (input[j] === '}' || input[j] === ']')) continue;
    }
    out += ch;
  }
  return out;
}

function loadLocalConfigForSync(): { sourcePath: string; shQuotedAsciiJson: string } | null {
  const candidates = [join(dir, 'config.json'), join(dir, '..', 'config.json')];
  const keyFields = ['asrApiKey', 'asr_api_key', 'apiKey', 'api_key', 'llmApiKey', 'llm_api_key'];
  for (const candidate of candidates) {
    if (!existsSync(candidate)) continue;
    const raw = stripJsonTrailingCommas(readFileSync(candidate, 'utf8').replace(/^\uFEFF/, ''));
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    const hasNonEmptyKey = keyFields.some(k => typeof parsed[k] === 'string' && String(parsed[k]).trim().length > 0);
    if (!hasNonEmptyKey) continue;
    const asciiJson = JSON.stringify(parsed, null, 2).replace(
      /[^\x09\x0A\x0D\x20-\x7E]/g,
      ch => '\\u' + ch.charCodeAt(0).toString(16).padStart(4, '0')
    );
    const shQuotedAsciiJson = "'" + asciiJson.replace(/'/g, "'\\''") + "'";
    return { sourcePath: candidate, shQuotedAsciiJson };
  }
  return null;
}

async function main(): Promise<void> {
  const mode = process.argv[2] ?? 'both';
  if (mode === '--help') {
    console.log(
      `& "${process.execPath}" ".\\install-ipa-deb.ts" [both|ipa|deb]\n` +
      '默认 (both) 通过 USB 先尝试安装 AirVoice7.ipa（若设备已由 DEB 安装系统应用 /Applications/AirVoice7.app 触发 PackageExtractionFailed，会自动跳过 IPA 继续安装 DEB），再安装 DEB 并检查后台服务；越狱设备也可直接指定 deb 模式。\n' +
      '若本地存在 6 字段 config.json（asrUrl/asrApiKey/asrModel 供键盘纯 ASR 语音转文字，llmUrl/llmApiKey/llmModel 供 Home 键 Siri DeepSeek 多轮连续对话）且含非空密钥，将自动同步至设备 /var/mobile/Library/AirVoice7/config.json。'
    );
    return;
  }
  if (!['both', 'ipa', 'deb'].includes(mode)) throw new Error('模式必须为 both、ipa 或 deb');
  const files = [exe('idevice_id')];
  if (mode !== 'deb') files.push(ipa, exe('ideviceinstaller'));
  if (mode !== 'ipa') files.push(deb, exe('iproxy'));
  for (const file of files) if (!existsSync(file)) throw new Error('缺少文件 ' + file);
  const devices = output(exe('idevice_id'), ['-l']).trim().split(/\s+/).filter(Boolean);
  if (devices.length !== 1) throw new Error('请通过 USB 只连接一台已信任此电脑的 iPad');
  const [id] = devices;
  if (mode !== 'deb') {
    console.log('正在通过 USB 安装 AirVoice7.ipa…');
    const ipaRes = spawnSync(exe('ideviceinstaller'), ['-u', id, '-i', ipa], { encoding: 'utf8' });
    const log = (ipaRes.stdout ?? '') + (ipaRes.stderr ?? '');
    if (log.trim()) console.log(log.trim());
    const ipaOk = !ipaRes.error && ipaRes.status === 0 && /Install:\s*Complete/i.test(log);
    if (!ipaOk) {
      if (mode === 'ipa') {
        if (ipaRes.error) throw ipaRes.error;
        throw new Error(log.trim() || '未收到 IPA 安装完成确认');
      }
      console.warn(
        '提示：AirVoice7.ipa 未完成安装（越狱设备若已通过 DEB 部署系统应用 /Applications/AirVoice7.app，installd 返回 PackageExtractionFailed 属预期现象）。\n' +
        'DEB 安装包已内置完整 /Applications/AirVoice7.app，现跳过重复 IPA 安装并继续安装 DEB 与同步配置…'
      );
    }
  }
  if (mode === 'ipa') return;
  const localCfg = loadLocalConfigForSync();
  console.log('正在通过 USB 安装 DEB。如出现 SSH 密码提示，请在此终端输入 iPad 的 root 密码。');

  const port = '49227';
  const proxy = spawn(exe('iproxy'), [port, '22', id], { stdio: 'inherit' });
  try {
    await new Promise<void>((resolve, reject) => {
      proxy.once('spawn', resolve);
      proxy.once('error', reject);
    });
    await delay(500);
    if (proxy.exitCode !== null) throw new Error('USB 端口转发启动失败');
    // SSH reads authentication prompts from the console and package bytes from stdin.
    const remoteSteps = [
      'set -e', 'umask 077', 'pkg=$(mktemp /tmp/airvoice7.XXXXXX)',
      'trap \'rm -f "$pkg"\' EXIT', 'cat > "$pkg"', 'dpkg -i "$pkg"',
      'dpkg-query -W -f=\'${Status}\\n\' com.local.airvoice7 | grep -Fx "install ok installed"'
    ];
    if (localCfg) {
      remoteSteps.push(
        'mkdir -p /var/mobile/Library/AirVoice7',
        'tmpcfg=$(mktemp /var/mobile/Library/AirVoice7/.config.XXXXXX)',
        'printf "%s\\n" ' + localCfg.shQuotedAsciiJson + ' > "$tmpcfg"',
        'chmod 0600 "$tmpcfg"',
        'chown mobile:mobile "$tmpcfg" 2>/dev/null || true',
        'mv -f "$tmpcfg" /var/mobile/Library/AirVoice7/config.json',
        'chown mobile:mobile /var/mobile/Library/AirVoice7 /var/mobile/Library/AirVoice7/config.json 2>/dev/null || true'
      );
    }
    remoteSteps.push('launchctl list | grep -F com.airvoice7.daemon');
    const remote = remoteSteps.join('; ');
    const fd = openSync(deb, 'r');
    try {
      const result = spawnSync('ssh.exe', ['-T', '-p', port, '-o', 'HostKeyAlgorithms=+ssh-rsa',
        '-o', 'HostKeyAlias=ipad-' + id, '-o', 'ConnectTimeout=10', 'root@127.0.0.1', remote],
        { stdio: [fd, 'inherit', 'inherit'] });
      if (result.error) throw result.error;
      if (result.status !== 0) throw new Error('SSH、DEB 安装或后台服务检查失败，请查看上方输出');
      console.log('DEB 已安装，launchctl 已列出后台服务。');
      if (localCfg) {
        console.log('已自动将本地密钥配置 (' + localCfg.sourcePath + ') 同步至 iPad /var/mobile/Library/AirVoice7/config.json (mobile:mobile)。');
      }
    } finally { closeSync(fd); }
  } finally { proxy.kill(); }
}

main().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});

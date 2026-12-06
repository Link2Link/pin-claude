// Host-level privacy policy for the local Claude launcher. HTTPS stays end-to-end.
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { isIP } from 'node:net';
import { networkInterfaces } from 'node:os';
import { SandboxManager as sandbox, SandboxRuntimeConfigSchema } from '@anthropic-ai/sandbox-runtime';

const [policyPath, ...command] = process.argv.slice(2);
if (!policyPath || !command.length) throw new Error('Expected a policy path and a command');
const policy = JSON.parse(readFileSync(policyPath, 'utf8'));
const model = new URL(process.env.ANTHROPIC_BASE_URL);
const modelPort = Number(model.port || (model.protocol === 'https:' ? 443 : 80));
const modelIP = model.hostname.replace(/^\[|\]$/g, '');
if (isIP(modelIP) && Object.values(networkInterfaces()).flat().some(iface => iface?.address === modelIP)) {
  throw new Error('模型 API 不能指向本机网络接口');
}
const publicVendorSites = new Set(policy.publicVendorSites);
const telemetryHosts = new Set(policy.telemetryHosts);
function inZone(name, zone) { return name === zone || name.endsWith(`.${zone}`); }

// Decide each host before DNS. SRT separately checks and pins resolved addresses
// on its direct dial. Using an upstream proxy would delegate DNS to that proxy.
if (['http_proxy', 'HTTP_PROXY', 'https_proxy', 'HTTPS_PROXY'].some(key => process.env[key])) {
  throw new Error('This privacy launcher requires direct host egress. Unset HTTP_PROXY/HTTPS_PROXY for the launcher so SRT can enforce the public-address policy.');
}
const config = SandboxRuntimeConfigSchema.parse({
  filesystem: policy.filesystem,
  network: { allowedDomains: [], deniedDomains: [], strictAllowlist: false, deniedResolvedAddresses: policy.deniedResolvedAddresses },
});
const audit = (allowed, host, port) => console.error(`[PrivacyPolicy] ${allowed ? 'ALLOW' : 'BLOCK'} ${host}:${port}`);
async function decide({host, port}) {
  let name;
  try { name = new URL(`https://${host}`).hostname.toLowerCase().replace(/\.$/, ''); }
  catch { return false; }
  const dnsName = name.includes('.') && !isIP(name.replace(/^\[|\]$/g, '')) &&
    name.length <= 253 && name.split('.').every(label => /^[a-z\d](?:[a-z\d-]{0,61}[a-z\d])?$/.test(label)) &&
    !['localhost','local','internal','home.arpa'].some(zone => inZone(name, zone));
  const vendor = policy.vendorZones.some(zone => inZone(name, zone));
  const allowed = !telemetryHosts.has(name) && (name === model.hostname
    ? port === modelPort
    : dnsName && (vendor ? publicVendorSites.has(name) && port === 443 : Number.isInteger(port) && port > 0 && port <= 65535));
  audit(allowed, name, port);
  return allowed;
}
const quote = value => `'${value.replaceAll("'", "'\\''")}'`;
const interrupt = new AbortController();
let child;
for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, () => { interrupt.abort(); child?.kill(signal); });
try {
  await sandbox.initialize(config, decide);
  const {argv, env} = await sandbox.wrapWithSandboxArgv(command.map(quote).join(' '), undefined, undefined, interrupt.signal);
  interrupt.signal.throwIfAborted();
  child = spawn(argv[0], argv.slice(1), {env, stdio:'inherit'});
  process.exitCode = await new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', (code, signal) => resolve(code ?? (signal === 'SIGINT' ? 130 : 143)));
  });
} finally {
  sandbox.cleanupAfterCommand();
  await sandbox.reset();
}

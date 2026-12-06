"""Resolve the Claude user's model endpoint once, before starting the sandbox."""
import ipaddress
import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit


def prepare(policy, session):
    directory = os.environ.get('CLAUDE_CONFIG_DIR') or Path.home() / '.claude'
    path = Path(directory) / 'settings.json'
    settings = json.loads(path.read_text(encoding='utf-8-sig')) if path.exists() else {}
    user_env = settings.get('env', {})
    user_url = user_env.get('ANTHROPIC_BASE_URL')
    shell_url = os.environ.get('ANTHROPIC_BASE_URL')
    base = user_url or shell_url or 'https://api.anthropic.com'
    if not isinstance(base, str) or re.search(r'[\s\x00-\x1f\x7f\\?#]', base):
        raise ValueError('模型 API 地址格式无效')
    url = urlsplit(base)
    host = (url.hostname or '').removesuffix('.').lower()
    port = url.port if url.port is not None else (443 if url.scheme == 'https' else 80)
    if url.scheme not in ('http', 'https') or not host or url.username is not None or not port:
        raise ValueError('模型 API 需要有效的 HTTP(S) 地址及端口，认证信息请放在单独的设置字段中')
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        labels = host.split('.')
        if (len(labels) < 2 or len(host) > 253 or
                not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in labels) or
                re.fullmatch(r'(?:[0-9]+|0x[0-9a-f]*)', labels[-1]) or
                any(host == zone or host.endswith('.' + zone) for zone in ('localhost', 'local', 'internal', 'home.arpa'))):
            raise ValueError('模型 API 需要公网主机名或公网 IP')
    else:
        # SRT applies its resolved-address guard to DNS answers. Check IP literals here.
        if (not address.is_global or address.is_multicast or address.compressed == '168.63.129.16' or
                (address.version == 6 and (address not in ipaddress.ip_network('2000::/3') or
                                           address.sixtofour is not None or address.teredo is not None))):
            raise ValueError('模型 API 不能使用受限 IP 地址')
        for rule in policy.get('deniedResolvedAddresses', []):
            if isinstance(rule, dict) and rule.get('port', port) != port:
                continue
            network = rule['range'] if isinstance(rule, dict) else rule
            if address in ipaddress.ip_network(network, strict=False):
                raise ValueError('模型 API 位于策略禁止的地址段')
        host = address.compressed
    if host in policy['telemetryHosts']:
        raise ValueError('模型 API 命中了遥测拦截名单')
    authority = f'[{host}]' if ':' in host else host
    origin = f'{url.scheme}://{authority}:{port}'
    os.environ['ANTHROPIC_BASE_URL'] = origin + url.path.rstrip('/')
    os.environ['PIN_CLAUDE_MODEL_AUTHORITY'] = f'{authority}:{port}'
    if session and (user_url or not shell_url):
        for key in ('ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN'):
            if key in user_env:
                os.environ[key] = user_env[key]
    print(f'本次模型 API {origin}', file=sys.stderr, flush=True)
    if url.scheme == 'http':
        print('HTTP 会明文传输模型请求和认证信息。', file=sys.stderr, flush=True)


if __name__ == '__main__':
    policy_file, kind, *command = sys.argv[1:]
    try:
        prepare(json.loads(Path(policy_file).read_text()), kind == 'session')
    except (OSError, ValueError, AttributeError, KeyError, TypeError) as error:
        # Some parser exceptions include their input; never include credentials in diagnostics.
        reason = str(error) if type(error) is ValueError and str(error).startswith('模型 API') else type(error).__name__
        sys.exit(f'无法读取模型 API 配置（{reason}）。请检查 Claude 用户设置和网络策略。')
    os.execvp(command[0], command)

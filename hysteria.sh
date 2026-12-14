#!/bin/bash
# Hysteria 2 安装与管理。以 root 运行 bash hysteria.sh，适用于 systemd Linux。
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin
export LC_ALL=C.UTF-8
umask 077
if (( EUID != 0 )); then echo '请以 root 身份运行。' >&2; exit 1; fi
if [[ ! -d /run/systemd/system ]]; then echo '需要 systemd。' >&2; exit 1; fi

packages=()
command -v curl >/dev/null || packages+=(curl)
command -v openssl >/dev/null || packages+=(openssl)
command -v runuser >/dev/null && command -v flock >/dev/null || packages+=(util-linux)
if command -v apt-get >/dev/null; then
    command -v ss >/dev/null && command -v ip >/dev/null || packages+=(iproute2)
    /usr/bin/python3 -I -c 'import yaml' 2>/dev/null || packages+=(python3 python3-yaml)
    if (( ${#packages[@]} )); then
        apt-get update
        apt-get install -y "${packages[@]}"
    fi
elif command -v dnf >/dev/null || command -v yum >/dev/null; then
    pkg=$(command -v dnf || command -v yum)
    command -v ss >/dev/null && command -v ip >/dev/null || packages+=(iproute)
    /usr/bin/python3 -I -c 'import yaml' 2>/dev/null || packages+=(python3 python3-pyyaml)
    if (( ${#packages[@]} )); then "$pkg" install -y "${packages[@]}"; fi
else
    echo '支持 apt、dnf 或 yum 系统。' >&2
    exit 1
fi
# 从独立文件描述符读取程序，保留标准输入给交互菜单。
exec /usr/bin/python3 -I /dev/fd/3 3<<'PYTHON'
import fcntl
import grp
import hashlib
import ipaddress
import json
import os
import platform
import pwd
import re
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import unicodedata
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import parse_qs, quote, urlencode, urlsplit

import yaml

BASE = Path('/etc/hysteria')
CONF = BASE / 'config.yaml'
STATE = BASE / '.state'
RESTORE = BASE / '.restore.json'
CERTS = BASE / 'certs'
CLIENT = Path('/root/hy')
BACKUPS = Path('/var/backups/hysteria-manager')
BINARY = Path('/usr/local/bin/hysteria')
UNIT = Path('/etc/systemd/system/hysteria-server.service')
TEMPLATE = UNIT.with_name('hysteria-server@.service')
SERVICE = 'hysteria-server'
DEFAULT_SITE = 'maimai.sega.jp'
QUIC = dict(initStreamReceiveWindow=16777216, maxStreamReceiveWindow=16777216,
            initConnReceiveWindow=33554432, maxConnReceiveWindow=33554432)


def run(*args, check=True, **kw):
    return subprocess.run([str(a) for a in args], check=check, **kw)


def output(*args):
    return run(*args, stdout=subprocess.PIPE).stdout.decode().strip()


def ok(*args):
    return run(*args, check=False, stdout=subprocess.DEVNULL,
               stderr=subprocess.DEVNULL).returncode == 0


COLOR = sys.stdout.isatty() and os.getenv('TERM') != 'dumb' and 'NO_COLOR' not in os.environ
CYAN, GREEN, YELLOW, RED, DIM = '1;36', '1;32', '1;33', '1;31', '2'


def paint(text, color):
    return '\033[{}m{}\033[0m'.format(color, text) if COLOR else text


def cells(text):
    plain = re.sub(r'\033\[[0-9;]*m', '', text)
    return sum(2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in plain)


def margin():
    return ' ' * max(0, (shutil.get_terminal_size().columns - 50) // 2)


def note(text):
    print(margin() + '  ' + text)


def panel(title, rows, status=None):
    """按终端显示列宽对齐左右两栏，窄屏时将右栏折到下一行。"""
    columns = shutil.get_terminal_size().columns
    width = min(50, columns - 2)
    framed = width >= 30
    inset = '  ' if width >= 38 else ' '
    inner = width - 2 - 2 * len(inset)
    edge = paint('│', '36')
    line = '─' * max(0, width - 2)
    pad = margin()
    heading = paint('Hysteria 2', CYAN) + '  ' + paint(title, '1')
    if cells(heading) > width - 6:
        heading = paint(title, CYAN)
    print()
    if framed:
        space = width - 4 - cells(heading)
        print(pad + paint('╭' + '─' * (space // 2), '36') + ' ' + heading + ' '
              + paint('─' * (space - space // 2) + '╮', '36'))
    else:
        print(paint(title, CYAN))

    def row(left, right=''):
        if not framed:
            print(left or right)
            if left and right:
                print('    ' + right)
            return
        gap = inner - cells(left) - cells(right)
        if left and right and gap < 1:
            row(left)
            row('', right)
            return
        print(pad + edge + inset + left + ' ' * gap + right + inset + edge)

    if status:
        if sum(map(cells, status)) + 2 > inner:
            for item in status:
                if item:
                    row(item)
        else:
            row(*status)
        print(pad + paint('├' + line + '┤', '36') if framed else '')
    for entry in rows:
        if entry is None:
            row(paint('─' * inner, DIM))
        else:
            row(*entry)
    if framed:
        print(pad + paint('╰' + line + '╯', '36'))


def ask(prompt, default=''):
    return input(margin() + paint('  › ', CYAN) + prompt.rstrip() + ' ').strip() or default


def confirm(question, default=False, danger=False, options=None):
    key = 'Y' if default else 'N'
    if options:
        rows = []
        for letter, text in zip(('Y', 'N'), options):
            badge = paint('默认', YELLOW) if letter == key else ''
            rows.append((paint('[' + letter + '] ', GREEN) + text, badge))
        panel(question, rows)
    else:
        note(paint(question, RED if danger else '1'))
    hint = '[Y/N]  默认 ' + key + '：'
    while True:
        answer = ask(paint(hint, CYAN)).upper()
        if not answer:
            return default
        if answer in ('Y', 'N'):
            return answer == 'Y'
        note(paint('请输入 Y 或 N，回车使用默认值。', YELLOW))


def menu(title, rows, default='', danger='', status=None):
    entries, choices = [], []
    for item in rows:
        if item is None:
            entries.append(None)
            continue
        key, label = item[:2]
        choices.append(key)
        detail = item[2] if len(item) == 3 else ''
        if key == danger:
            label = paint(label, RED)
        if key == default:
            detail = paint('默认', YELLOW)
        shortcut = paint('[' + key + '] ', GREEN if key != '0' else '36')
        entries.append((shortcut + label, detail))
    panel(title, entries, status)
    prompt = '请输入选项 [{}-{}]：'.format(min(choices), max(choices))
    while True:
        answer = ask(prompt, default)
        if answer in choices:
            return answer
        note(paint('选项无效，请重新输入。', YELLOW))


def switch_status(enabled):
    return paint('已开启', GREEN) if enabled else paint('已关闭', YELLOW)


def service_status():
    if not BINARY.is_file():
        return ('当前服务  ' + paint('尚未安装', YELLOW), '')
    state = paint(' 运行中 ', '30;102') if active() else paint(' 已停止 ', '30;101')
    enabled = ok('systemctl', 'is-enabled', '--quiet', SERVICE)
    boot = paint(' 已开启 ', '30;105') if enabled else paint(' 已关闭 ', '30;103')
    return ('当前服务 ' + state, '开机自启 ' + boot)


def password():
    value = input(margin() + paint('  › ', CYAN) + '密码（明文，回车随机）： ')
    return value or secrets.token_hex(16)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def data_text(obj):
    return json.dumps(obj, ensure_ascii=False, indent=2) + '\n'


def yaml_text(obj):
    text = yaml.safe_dump(obj, allow_unicode=True, default_flow_style=False)
    require(yaml.safe_load(text) == obj, 'YAML 回读不一致')
    return text


def write(path, content, mode=0o600, gid=0):
    """在目标目录写临时文件，同一文件系统内替换。"""
    require(not path.is_symlink(), '拒绝覆盖符号链接 ' + str(path))
    with tempfile.NamedTemporaryFile(dir=str(path.parent), delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(content.encode() if isinstance(content, str) else content)
            os.fchown(f.fileno(), 0, gid)
            os.fchmod(f.fileno(), mode)
            f.flush()
            os.fsync(f.fileno())
            os.replace(str(tmp), str(path))
        finally:
            if tmp.exists():
                tmp.unlink()


def service_identity():
    name = output('systemctl', 'show', '-p', 'User', '--value', SERVICE) or 'root'
    group = output('systemctl', 'show', '-p', 'Group', '--value', SERVICE)
    user = pwd.getpwnam(name)
    gid = grp.getgrnam(group).gr_gid if group else user.pw_gid
    return name, grp.getgrgid(gid).gr_name, gid


def directory(path, gid=0):
    require(not path.is_symlink(), '目录不能为符号链接 ' + str(path))
    path.mkdir(parents=True, exist_ok=True)
    os.chown(str(path), 0, gid)
    path.chmod(0o750 if gid else 0o700)


def check_readable(config):
    user, group, _ = service_identity()
    for path in (CONF, config['tls']['cert'], config['tls']['key']):
        require(ok('runuser', '-u', user, '-g', group, '--', 'test', '-r', path),
                '{} 无法读取 {}，请检查目录与文件权限'.format(user, path))


def port(value):
    require(re.fullmatch(r'[0-9]{1,5}', str(value)) and 1 <= int(value) <= 65535,
            '端口须为 1 至 65535 的十进制数')
    return int(value)


def split_ports(spec):
    ranges = []
    for part in spec.split(','):
        lower, sep, upper = part.strip().partition('-')
        low = port(lower)
        high = port(upper) if sep else low
        require(low <= high, '末尾端口不能小于起始端口')
        ranges.append((low, high))
    first = ranges[0][0]
    return first, ranges if ranges != [(first, first)] else []


def port_spec(number, ranges):
    return ','.join(str(a) if a == b else '{}-{}'.format(a, b)
                    for a, b in ranges) or str(number)


def listen(config):
    host, sep, spec = config.get('listen', ':443').rpartition(':')
    require(sep, '无法读取监听地址')
    main, span = split_ports(spec)
    return host, main, span


def check_ports(number, ranges):
    pid = output('systemctl', 'show', '-p', 'MainPID', '--value', SERVICE) if active() else ''
    for line in output('ss', '-Hulnp').splitlines():
        owners = set(re.findall(r'pid=(\d+),', line))
        if pid and pid != '0' and owners == {pid}:
            continue
        local = line.split()[3].rsplit(':', 1)[-1]
        if local.isdecimal():
            busy = int(local)
            require(busy != number, '端口 {} 已占用'.format(busy))
            require(not any(a <= busy <= b for a, b in ranges),
                    '范围内已有 UDP 服务占用端口 {}'.format(busy))


def pick_ports(config):
    host, current, ranges = listen(config)
    note('当前端口  ' + port_spec(current, ranges))
    note('也可直接输入端口组合，例如 443,8443,21000-21010')
    while True:
        try:
            raw = ask('UDP 主端口（回车随机）：')
            number, ranges = split_ports(raw or str(2000 + secrets.randbelow(63536)))
            check_ports(number, ranges)
            if not ranges and confirm('启用端口跳跃？'):
                low = port(ask('起始端口：'))
                high = port(ask('末尾端口：'))
                require(low < high, '末尾端口必须大于起始端口')
                ranges = [(number, number), (low, high)]
                check_ports(number, ranges)
            config['listen'] = host + ':' + port_spec(number, ranges)
            return
        except ValueError as exc:
            print(exc)


def domain_name(value):
    domain = value.rstrip('.').encode('idna').decode().lower()
    require(len(domain) <= 253 and all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', s)
                                       for s in domain.split('.')), '域名格式错误')
    return domain


def set_site(config):
    current = config.get('masquerade') or {}
    proxy = current.get('proxy') or {}
    note('伪装网站响应 HTTP/3 访问。')
    note('默认域名  ' + paint(DEFAULT_SITE, CYAN))
    if current:
        host = urlsplit(proxy.get('url', '')).hostname
        note('当前设置  ' + paint(host or current.get('type', '自定义'), CYAN))
        site = ask('新域名（回车保留）：')
        if not site:
            return
    else:
        site = ask('伪装域名（回车默认）：', DEFAULT_SITE)
    site = re.sub(r'^https://', '', site).rstrip('/')
    config['masquerade'] = {'type': 'proxy', 'proxy': {
        'url': 'https://' + domain_name(site), 'rewriteHost': True}}


def set_mode(config, enabled):
    items = config.get('outbounds', [])
    custom = [item for item in items if item.get('name') != 'direct_v4_first']
    if enabled:
        custom.insert(0, {'name': 'direct_v4_first', 'type': 'direct',
                          'direct': {'mode': '46'}})
    if custom:
        config['outbounds'] = custom
    else:
        config.pop('outbounds', None)


def choose_obfs(current=False):
    print()
    note('Salamander 会打乱数据包。')
    note('两端需使用相同的混淆密码。')
    return confirm('启用混淆？', default=current, options=(
        '开启，附带密码',
        '关闭，链接更短',
    ))


def set_obfs(config, enabled):
    if enabled:
        config['obfs'] = {'type': 'salamander', 'salamander': {'password': secrets.token_hex(16)}}
    else:
        config.pop('obfs', None)


def interface_ipv6():
    """仅列出已启用网卡上的可用公网单播地址，避免将临时出口写入节点。"""
    result = []
    proc = run('ip', '-6', '-o', 'addr', 'show', 'up', 'scope', 'global',
               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if proc.returncode:
        return result
    skip = {'temporary', 'deprecated', 'tentative', 'dadfailed'}
    for line in proc.stdout.decode(errors='replace').splitlines():
        fields = line.split()
        if len(fields) < 4 or fields[2] != 'inet6' or skip.intersection(fields[4:]):
            continue
        try:
            addr = ipaddress.IPv6Interface(fields[3]).ip
        except ValueError:
            continue
        if addr.is_global and addr in ipaddress.IPv6Network('2000::/3') and str(addr) not in result:
            result.append(str(addr))
    return result


def addresses():
    result = interface_ipv6()
    proc = run('curl', '-q', '-fsS', '-4', '--max-time', '6', 'https://ip.sb',
               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if proc.returncode == 0:
        try:
            result.insert(0, str(ipaddress.IPv4Address(proc.stdout.decode().strip())))
        except ValueError:
            pass
    return result


def choose_ip(family, saved, candidates, fresh):
    label = 'IPv' + str(family)
    note(paint(label, CYAN) + ('  回车保留，输入 - 移除' if saved else ''))
    if saved:
        note('当前  ' + paint(saved, GREEN))
        if family == 6 and saved not in candidates:
            note(paint('网卡未列出此地址，请核对。', YELLOW))
    source = '网卡' if family == 6 else '出口'
    for i, addr in enumerate(candidates, 1):
        note('[{}] {}  {}'.format(i, source, addr))
    default = saved
    if not saved:
        if fresh and len(candidates) == 1:
            default = candidates[0]
            note('回车采用 [1]，输入 - 跳过。')
        else:
            note('回车跳过，可手填 VPS 地址。')
    while True:
        raw = ask('编号或地址：' if candidates else '地址：')
        if not raw:
            return default
        if raw == '-':
            return None
        if raw.isdecimal() and len(raw) <= 6 and 1 <= int(raw) <= len(candidates):
            return candidates[int(raw) - 1]
        try:
            addr = ipaddress.ip_address(raw)
            if addr.version == family and '%' not in raw and not addr.is_unspecified and not addr.is_multicast:
                return str(addr)
        except ValueError:
            pass
        note(paint('请填 ' + label + ' 地址或有效编号。', YELLOW))


def choose_addresses(previous):
    saved = {}
    for value in previous:
        addr = ipaddress.ip_address(value)
        saved[addr.version] = str(addr)
    found = addresses()
    ips = []
    print()
    note('节点 IP · 请对照 VPS 面板选择')
    for family in (4, 6):
        candidates = [addr for addr in found if ipaddress.ip_address(addr).version == family]
        addr = choose_ip(family, saved.get(family), candidates, fresh=not previous)
        if addr:
            ips.append(addr)
    require(ips, '未取得有效地址，已保留现有配置')
    return ips


def read_old_state(path=None):
    if path is None:
        path = STATE
    if not path.exists():
        return {}
    try:
        text = path.read_text()
        if text.lstrip().startswith('{'):
            state = json.loads(text)
        else:
            # 兼容 KEY="value" 格式，只取元数据，不执行 shell 语句。
            state = dict(re.findall(r'^([A-Z0-9_]+)="([^"\n]*)"$', text, re.M))
        require(state and isinstance(state.get('IPS', []), list), '无效状态')
        for addr in state.get('IPS', []):
            require(isinstance(addr, str), '无效地址')
            ipaddress.ip_address(addr)
        if state.get('DOMAIN'):
            require(isinstance(state['DOMAIN'], str), '无效域名')
            domain_name(state['DOMAIN'])
        require(state.get('CERT_TYPE') in (None, '', 'self', 'custom', 'acme'), '无效证书类型')
        if state.get('FIRSTPORT'):
            port(state['FIRSTPORT'])
            port(state['ENDPORT'])
        return state
    except (KeyError, ValueError, TypeError):
        note('状态记录损坏，将从现有配置和节点文件恢复。原文件在替换前会备份。')
        return {}


def legacy_info(config):
    state = read_old_state()
    domain = state.get('DOMAIN')
    previous = list(state.get('IPS', []))
    short_link = state.get('SHORT_LINK') is True
    old_span = None
    urls = CLIENT / 'url.txt'
    if urls.is_file():
        for line in urls.read_text().splitlines():
            if not line.startswith('hysteria2://'):
                continue
            addr = line.split('?', 1)[0].rstrip('/').rsplit('@', 1)[-1]
            host, _, spec = addr.rpartition(':')
            try:
                ip = str(ipaddress.ip_address(host.strip('[]')))
                number, span = split_ports(spec)
            except ValueError:
                continue
            if number != listen(config)[1]:
                continue
            if ip not in previous and not state.get('IPS'):
                previous.append(ip)
            if len(span) == 2 and span[0] == (number, number) and span[1][0] < span[1][1]:
                old_span = old_span or span[1]
            params = parse_qs(line.partition('?')[2].split('#')[0])
            domain = domain or params.get('sni', [''])[0]
            if 'SHORT_LINK' not in state and params.get('insecure') == ['1']:
                short_link = 'pinSHA256' not in params
    if state.get('FIRSTPORT') and str(listen(config)[1]) == str(state.get('PORT')):
        old_span = (port(state['FIRSTPORT']), port(state['ENDPORT']))
    meta = {'DOMAIN': domain, 'CERT_TYPE': state.get('CERT_TYPE'), 'IPS': previous,
            'SHORT_LINK': short_link}
    if isinstance(state.get('MANAGED'), dict):
        meta['MANAGED'] = state['MANAGED']
    if old_span and not listen(config)[2]:
        meta['legacy'] = [listen(config)[1], *old_span]
    return meta


def load_existing():
    require(CONF.is_file(), '未检测到服务端配置，请先安装')
    text = CONF.read_text()
    config = yaml.safe_load(text)
    require(isinstance(config, dict) and config.get('auth', {}).get('type') == 'password'
            and 'tls' in config, '自动迁移支持密码认证和文件证书，其他配置请使用仅更新内核')
    if isinstance(config['auth'].get('password'), (bool, int, float)):
        # 旧模板可能把数字密码写成裸值，从原文读取以保留前导零。
        config['auth']['password'] = yaml.load(text, Loader=yaml.BaseLoader)['auth']['password']
    meta = legacy_info(config)
    domain = meta['DOMAIN']
    if not domain:
        client = CLIENT / 'hy-client.yaml'
        if client.is_file():
            sni = re.search(r'^\s*sni:\s*(\S+)', client.read_text(), re.M)
            if sni:
                domain = sni.group(1).strip("'\"")
    meta['DOMAIN'] = domain_name(domain or ask('请输入原证书域名：'))
    if not meta['CERT_TYPE']:
        cert = config['tls']['cert']
        issuer = output('openssl', 'x509', '-in', cert, '-noout', '-issuer')
        subject = output('openssl', 'x509', '-in', cert, '-noout', '-subject')
        meta['CERT_TYPE'] = 'self' if issuer.partition('=')[2] == subject.partition('=')[2] else 'custom'
        if meta['CERT_TYPE'] == 'custom' and (ACME_ROOT / meta['DOMAIN'] / 'acme.sh').is_file():
            meta['CERT_TYPE'] = 'acme'
    if meta.get('legacy'):
        config['listen'] = config.get('listen', ':443') + ',{}-{}'.format(*meta['legacy'][1:])
    return config, meta


CLIENT_NAMES = {'url.txt', 'url-nohop.txt', 'surge.txt', 'clash-meta.yaml',
                'hy-client.yaml', 'hy-client.json'}
FAMILY_FILES = {'hy-client-ipv{}.{}'.format(family, ext)
                for family in (4, 6) for ext in ('yaml', 'json')}


def file_digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def record_certificates(meta, *paths):
    managed = meta.setdefault('MANAGED', {})
    for path in paths:
        # ACME 会定期替换证书内容，按受管理的部署路径识别。
        managed[str(path)] = 'acme' if meta['CERT_TYPE'] == 'acme' else file_digest(path)


def write_clients(tx, meta, files, links_only=False):
    managed = meta.setdefault('MANAGED', {})
    for name, text in files.items():
        path = CLIENT / name
        tx.save(path)
        write(path, text)
        managed[str(path)] = file_digest(path)
    if not links_only:
        for name in FAMILY_FILES.difference(files):
            path = CLIENT / name
            digest = managed.pop(str(path), None)
            if digest and path.is_file() and not path.is_symlink() and file_digest(path) == digest:
                tx.save(path)
                path.unlink()


def managed_files(config):
    """旧版只认已知格式及当前证书，新版还需核对生成时的摘要。"""
    require(not CLIENT.is_symlink() and not CERTS.is_symlink(), '请先检查客户端或证书目录的符号链接')
    state = read_old_state()
    managed = state.get('MANAGED')
    if not isinstance(managed, dict):
        managed = {}
    files = []
    for name in sorted(CLIENT_NAMES | FAMILY_FILES):
        path = CLIENT / name
        if not path.is_file() or path.is_symlink():
            continue
        digest = managed.get(str(path))
        if digest:
            if file_digest(path) == digest:
                files.append(path)
        elif name in CLIENT_NAMES and 'MANAGED' not in state:
            # 兼容旧节点尚未记录摘要的输出，避免删除碰巧同名的其他文件。
            text = path.read_text(errors='replace')
            if name.startswith('url'):
                known = text.startswith('hysteria2://') and 'Studio-Hysteria2' in text
            elif name == 'surge.txt':
                known = text.startswith(('HY2-ipv', '# 密码含分隔符'))
            elif name == 'clash-meta.yaml':
                known = 'Studio-Hysteria2' in text and 'hysteria2' in text
            else:
                known = all(key in text for key in ('server', 'auth', '127.0.0.1:5080', 'fastOpen'))
            if known:
                files.append(path)
    tls = config.get('tls') or {}
    for path in CERTS.iterdir() if CERTS.is_dir() else ():
        if path.suffix not in ('.crt', '.key') or not path.is_file() or path.is_symlink():
            continue
        digest = managed.get(str(path))
        if digest:
            if digest == 'acme' or file_digest(path) == digest:
                files.append(path)
        elif 'MANAGED' not in state and isinstance(tls, dict) and str(path) in (tls.get('cert'), tls.get('key')):
            if path.stem in ('self', 'custom', state.get('DOMAIN')):
                files.append(path)
    return files


def client_files(config, meta, cert_bytes):
    domain = meta['DOMAIN']
    ips = meta['IPS']
    require(ips, '缺少客户端 IP')
    _, number, span = listen(config)
    spec = port_spec(number, span)
    auth = config['auth']['password']
    require(isinstance(auth, str) and auth, '请将服务端密码设为非空字符串')
    obfs = config.get('obfs', {})
    require(not obfs or obfs['type'] == 'salamander', '无法自动导出这种混淆配置')
    key = obfs.get('salamander', {}).get('password')
    insecure = meta['CERT_TYPE'] == 'self'
    tls = {'sni': domain, 'insecure': insecure}
    query = {'sni': domain}
    if insecure:
        leaf = cert_bytes.decode().split('-----END CERTIFICATE-----')[0] + '-----END CERTIFICATE-----'
        pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf)).hexdigest()
        tls['pinSHA256'] = pin
        query['insecure'] = '1'
        if not meta.get('SHORT_LINK'):
            query['pinSHA256'] = pin
    if key:
        query.update({'obfs': 'salamander', 'obfs-password': key})
    links, single, surge = [], [], []
    proxies, files = [], {}
    for ip in ips:
        version = ipaddress.ip_address(ip).version
        host = '[{}]'.format(ip) if version == 6 else ip
        label = 'Studio-Hysteria2-ipv{}'.format(version)
        prefix = 'hysteria2://{}@{}:'.format(quote(auth, safe=''), host)
        suffix = '/?{}#{}'.format(urlencode(query), label)
        single.append(prefix + str(number) + suffix + '-single')
        links.append(prefix + spec + suffix)
        if span:
            links.append(single[-1])
        client = {'server': host + ':' + spec, 'auth': auth, 'tls': tls, 'quic': QUIC,
                  'fastOpen': True, 'socks5': {'listen': '127.0.0.1:5080'},
                  'transport': {'udp': {'hopInterval': '30s'}}}
        proxy = {'name': label if len(ips) > 1 else 'Studio-Hysteria2',
                 'type': 'hysteria2', 'server': ip, 'port': number,
                 'password': auth, 'sni': domain, 'skip-cert-verify': insecure}
        if insecure:
            proxy['fingerprint'] = pin
        if span:
            proxy['ports'] = spec
        if key:
            client['obfs'] = obfs
            proxy.update({'obfs': 'salamander', 'obfs-password': key})
        proxies.append(proxy)
        for ext, text in [('yaml', yaml_text(client)), ('json', data_text(client))]:
            files.setdefault('hy-client.' + ext, text)
            files['hy-client-ipv{}.{}'.format(version, ext)] = text
        if any(c in auth for c in '\r\n') or ('"' in auth and ',' in auth):
            surge.append('# 密码含分隔符，无法可靠导出 Surge。请修改密码。')
            continue
        surge_password = '"{}"'.format(auth) if ',' in auth or auth.strip() != auth else auth
        line = 'HY2-ipv{} = hysteria2, {}, {}, password={}, sni={}'.format(
            version, ip, number, surge_password, domain)
        if insecure:
            line += ', server-cert-fingerprint-sha256=' + pin
        if key:
            line += ', salamander-password=' + key
        if span:
            line += ', port-hopping=' + spec.replace(',', ';')
        surge.append(line)
    clash = {'mixed-port': 7890, 'allow-lan': False, 'mode': 'rule', 'log-level': 'info',
             'ipv6': True, 'proxies': proxies,
             'proxy-groups': [{'name': 'Proxy', 'type': 'select', 'proxies': [p['name'] for p in proxies]}],
             'rules': ['GEOIP,CN,DIRECT', 'MATCH,Proxy']}
    files.update({'url.txt': '\n'.join(links) + '\n', 'url-nohop.txt': '\n'.join(single) + '\n',
                  'surge.txt': '\n'.join(surge) + '\n', 'clash-meta.yaml': yaml_text(clash)})
    return files

RELEASES = 'https://github.com/HyNetworks/hysteria/releases'
CURL = ('curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
        '--connect-timeout', '10', '--max-time', '180', '--retry', '2')
ACME_ROOT = Path('/var/lib/hysteria-manager-acme')
CRON = Path('/etc/cron.d/hysteria-manager')
ACME_SHA = 'c46b41a61c96f67d424e4b4e476907c964b81d53cf94358a9c1d363a4f99c3a4'


def download(url, target, digest):
    run(*CURL, '-o', target, url)
    require(hashlib.sha256(target.read_bytes()).hexdigest() == digest,
            '下载内容 SHA-256 校验失败 ' + target.name)
    return target


def installer(tmp):
    # 仅在管理器的私有临时目录中展开，退出时由 TemporaryDirectory 清理。
    target = tmp / 'install_server.sh'
    target.write_bytes(INSTALLER_SOURCE.encode('utf-8'))
    return target


def version(path):
    match = re.search(r'Version:\s+v(\d+\.\d+\.\d+)', output(path, 'version'))
    require(match, '无法确认内核版本')
    return tuple(map(int, match.group(1).split('.')))


def fetch_binary(tmp, skip_identical=False):
    arch = {'amd64': 'amd64', 'x86_64': 'amd64', 'aarch64': 'arm64', 'arm64': 'arm64',
            'i386': '386', 'i686': '386', 'armv5tel': 'armv5', 'armv6l': 'arm',
            'armv7l': 'arm', 's390x': 's390x', 'mipsel': 'mipsle', 'mipsle': 'mipsle',
            'riscv64': 'riscv64', 'loongarch64': 'loong64'}.get(platform.machine())
    require(arch, '不支持当前处理器架构')
    url = output(*CURL, '-I', '-o', '/dev/null', '-w', '%{url_effective}', RELEASES + '/latest')
    match = re.fullmatch(r'https://github.com/(?:HyNetworks|apernet)/hysteria/releases/tag/app(?:/|%2F)v(2\.\d+\.\d+)', url, re.I)
    require(match, '获取官方最新版本失败')
    tag = match.group(1)
    target = tuple(map(int, tag.split('.')))
    require(target >= (2, 14, 0), '发布版本过旧，请检查网络或缓存')
    if BINARY.exists():
        require(target >= version(BINARY), '远端版本低于本地版本，已停止更新')
    base = RELEASES + '/download/app/v' + tag + '/'
    hashes = output(*CURL, base + 'hashes.txt')
    if tag == '2.14.0':
        require(hashlib.sha256((hashes + '\n').encode()).hexdigest() ==
                'ab844879a3323b948c2fcd338c4d06a888255e44963b985ac98cd4b32e8a5627',
                'v2.14.0 校验清单不匹配')
    name = 'hysteria-linux-' + arch
    digest = re.search(r'^([0-9a-f]{64})\s+\*?(?:build/)?' + name + r'$', hashes, re.M)
    require(digest, '发布包缺少对应架构的校验值')
    if (skip_identical and BINARY.is_file() and version(BINARY) == target
            and file_digest(BINARY) == digest.group(1)):
        return None
    print('下载并校验 Hysteria v' + tag)
    return download(base + name, tmp / name, digest.group(1)), target


def install_packages(*names):
    pkg = shutil.which('apt-get') or shutil.which('dnf') or 'yum'
    if pkg.endswith('apt-get'):
        run(pkg, 'update')
    run(pkg, 'install', '-y', *names)


def issue(domain):
    local = set(addresses())
    try:
        records = {r[4][0] for r in socket.getaddrinfo(domain, 80, type=socket.SOCK_STREAM)}
    except socket.gaierror:
        records = set()
    if not local.intersection(records):
        print('DNS 未匹配到当前主机。解析地址', sorted(records), '本机地址', sorted(local))
        require(confirm('仍要尝试申请？'), '已取消申请')
    with mutation():
        return issue_locked(domain, records)


def issue_locked(domain, records):
    deb = bool(shutil.which('apt-get'))
    install_packages('socat', 'cron' if deb else 'cronie')
    run('systemctl', 'enable', '--now', 'cron' if deb else 'crond')
    directory(ACME_ROOT)
    home = ACME_ROOT / domain
    directory(home)
    acme = home / 'acme.sh'
    if not acme.exists() or hashlib.sha256(acme.read_bytes()).hexdigest() != ACME_SHA:
        with tempfile.TemporaryDirectory() as tmp:
            script = download('https://raw.githubusercontent.com/acmesh-official/acme.sh/3.1.2/acme.sh',
                              Path(tmp) / 'acme.sh', ACME_SHA)
            write(acme, script.read_bytes(), 0o700)
    cmd = [acme, '--home', home, '--server', 'letsencrypt']
    args = ['--issue', '-d', domain, '--standalone', '-k', 'ec-256', '--accountemail', 'admin@' + domain]
    if records and all(':' in addr for addr in records):
        args.append('--listen-v6')
    result = run(*cmd, *args, check=False)
    require(result.returncode in (0, 2), '签发失败，请检查域名和 TCP 80 端口')
    return home / (domain + '_ecc')


def choose_short_link(config, current=False):
    print()
    note(paint('自签证书', CYAN) + '  两种方式均加密。')
    if config.get('obfs'):
        note('两种链接均保留混淆参数。')
    return confirm('精简链接？', default=current, options=(
        '精简版  ' + paint('不验证身份', YELLOW),
        '完整版  核对指纹',
    ))


def choose_cert(config, meta, tmp):
    choice = menu('证书设置', [
        ('1', '自签证书'),
        ('2', 'ACME 申请', '域名证书'),
        ('3', '导入证书', '自定义路径'),
    ], default='1')
    if choice == '1':
        kind, domain = 'self', 'www.bing.com'
        cert, key = tmp / 'cert.crt', tmp / 'private.key'
        run('openssl', 'ecparam', '-genkey', '-name', 'prime256v1', '-out', key)
        run('openssl', 'req', '-new', '-x509', '-days', '3650', '-key', key,
            '-out', cert, '-subj', '/CN=' + domain)
    elif choice == '2':
        kind, domain = 'acme', domain_name(ask('证书域名：'))
        issued = issue(domain)
        cert, key = issued / 'fullchain.cer', issued / (domain + '.key')
    elif choice == '3':
        kind, domain = 'custom', domain_name(ask('证书域名：'))
        cert = Path(ask('证书绝对路径：'))
        key = Path(ask('私钥绝对路径：'))
        require(cert.is_absolute() and key.is_absolute(), '需要绝对路径')
        print('将复制证书和私钥到专用目录。外部证书续期后请重新导入。')
    else:
        raise ValueError('证书选项无效')
    meta.update(DOMAIN=domain, CERT_TYPE=kind,
                SHORT_LINK=kind == 'self' and choose_short_link(config))
    config.setdefault('tls', {}).update(cert=str(cert), key=str(key))


def certificate(config, meta):
    cert, key = (Path(config['tls'][k]) for k in ('cert', 'key'))
    require(cert.is_file() and key.is_file(), '证书或私钥不存在')
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(cert), str(key), password=lambda: b'')
    require(ok('openssl', 'x509', '-in', cert, '-noout', '-checkend', '0'), '证书已过期')
    if meta['CERT_TYPE'] != 'self':
        check = output('openssl', 'x509', '-in', cert, '-noout', '-checkhost', meta['DOMAIN'])
        require('does match certificate' in check, '证书域名不匹配')
    return cert.read_bytes(), key.read_bytes()


def renewal(config, meta):
    domain = meta['DOMAIN']
    home = ACME_ROOT / domain
    if meta['CERT_TYPE'] != 'acme':
        if CRON.exists():
            CRON.unlink()
        return
    require((home / 'acme.sh').is_file(), '缺少 ACME 工具，无法部署续期任务')
    run(home / 'acme.sh', '--home', home, '--install-cert', '--ecc', '-d', domain,
        '--key-file', config['tls']['key'], '--fullchain-file', config['tls']['cert'],
        '--reloadcmd', 'systemctl try-restart hysteria-server')
    schedule_renewal(domain)


def schedule_renewal(domain):
    home = ACME_ROOT / domain_name(domain)
    write(CRON, '23 3 * * * root /usr/bin/flock -w 1800 /run/hysteria-manager.lock '
          '{0}/acme.sh --cron --home {0}\n'.format(home), 0o600)


def active():
    return ok('systemctl', 'is-active', '--quiet', SERVICE)


def wait_service(config):
    number = None
    if config is not None:
        _, main, span = listen(config)
        number = min(low for low, _ in span) if span else main
    for _ in range(20):
        time.sleep(0.25)
        if not active():
            continue
        pid = output('systemctl', 'show', '-p', 'MainPID', '--value', SERVICE)
        sockets = output('ss', '-Hulnp')
        for line in sockets.splitlines():
            if ('pid=' + pid + ',') in line and (number is None or line.split()[3].endswith(':' + str(number))):
                time.sleep(0.3)
                if active() and pid == output('systemctl', 'show', '-p', 'MainPID', '--value', SERVICE):
                    return
    raise RuntimeError('服务未正常监听，请查看 journalctl -u hysteria-server -n 30')


def snapshot():
    paths = [CONF, STATE, RESTORE, BINARY, UNIT, TEMPLATE, CRON, CLIENT, CERTS]
    for folder in (CLIENT, CERTS):
        if folder.is_dir() and not folder.is_symlink():
            paths.extend(sorted(folder.iterdir()))
    result = {}
    for path in paths:
        try:
            st = path.lstat()
            result[path] = (st.st_ino, st.st_size, st.st_ctime_ns)
        except FileNotFoundError:
            pass
    return result


initial_snapshot = None


@contextmanager
def mutation():
    # 选择菜单或下载内核时不占用续期锁。提交前防止覆盖另一个会话的新配置。
    with open('/run/hysteria-manager.lock', 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('管理操作或证书续期正在运行，请稍后重试')
        require(initial_snapshot is None or initial_snapshot == snapshot(),
                '操作期间配置或证书已变更，请重新打开菜单')
        yield


class Transaction:
    """记录本次写入的文件与目录权限，服务恢复前先恢复旧文件。"""
    def __init__(self):
        self.files = {}
        self.dirs = {}
        self.undo_rules = []
        self.running = active()
        self.enabled = ok('systemctl', 'is-enabled', '--quiet', SERVICE)
        self.restart = False
        directory(BACKUPS)
        self.backup = Path(tempfile.mkdtemp(prefix=time.strftime('%Y%m%d-%H%M%S-'), dir=str(BACKUPS)))
        print('备份目录', self.backup)

    def save(self, *paths):
        for path in paths:
            if path in self.files:
                continue
            require(not path.is_symlink(), '请先检查符号链接 ' + str(path))
            copy = None
            if path.exists():
                copy = self.backup / path.relative_to('/')
                copy.parent.mkdir(parents=True, exist_ok=True)
                run('cp', '-a', path, copy)
            self.files[path] = copy

    def save_dir(self, path):
        require(not path.is_symlink(), '请先检查目录 ' + str(path))
        self.dirs[path] = path.stat() if path.is_dir() else None

    def __enter__(self):
        return self

    def __exit__(self, exc, value, trace):
        if exc is None:
            return
        print('操作中断，正在恢复备份…', file=sys.stderr)
        failures = []
        def restore(func, *args):
            try:
                func(*args)
            except Exception as err:
                failures.append(str(err))

        if self.restart:
            run('systemctl', 'stop', SERVICE, check=False)
        for path, st in self.dirs.items():
            if st and not path.exists():
                restore(path.mkdir)
        for path, old in reversed(list(self.files.items())):
            if old:
                if old.is_dir():
                    restore(run, 'cp', '-a', '--remove-destination', str(old) + '/.', path)
                    restore(run, 'diff', '-qr', old, path)
                else:
                    restore(run, 'cp', '-a', '--remove-destination', old, path)
                    restore(run, 'cmp', '-s', old, path)
                try:
                    saved, restored = old.stat(), path.stat()
                    if (saved.st_uid, saved.st_gid, saved.st_mode) != (
                            restored.st_uid, restored.st_gid, restored.st_mode):
                        failures.append('权限未恢复：' + str(path))
                except OSError as err:
                    failures.append(str(err))
            elif path.is_file():
                restore(path.unlink)
        for path, st in reversed(list(self.dirs.items())):
            if st:
                restore(os.chown, str(path), st.st_uid, st.st_gid)
                restore(path.chmod, st.st_mode & 0o7777)
            elif path.is_dir() and not any(path.iterdir()):
                restore(path.rmdir)
        for cmd in reversed(self.undo_rules):
            restore(run, *cmd)
        if self.restart:
            restore(run, 'systemctl', 'daemon-reload')
            if self.enabled != ok('systemctl', 'is-enabled', '--quiet', SERVICE):
                restore(run, 'systemctl', 'enable' if self.enabled else 'disable', SERVICE)
            if self.running:
                restore(run, 'systemctl', 'restart', SERVICE)
                restore(wait_service, None)
        if failures:
            print('恢复未完全成功，请检查备份', self.backup, *failures, sep='\n', file=sys.stderr)
        else:
            print('已恢复原文件和服务状态。', file=sys.stderr)


def remove_old_rules(tx, legacy):
    """仅匹配旧模板里记录的端口和目标，不清空公共链。"""
    if not legacy:
        return
    number, low, high = legacy
    for tool, suffix in [('iptables', 'v4'), ('ip6tables', 'v6')]:
        if not shutil.which(tool):
            continue
        base = [tool, '-w', '-t', 'nat']
        target = ['-p', 'udp', '-m', 'udp', '--dport', '{}:{}'.format(low, high),
                  '-j', 'DNAT', '--to-destination', ':' + str(number)]
        jump = ['-p', 'udp', '-j', 'HY2_HOP']
        rules = [('PREROUTING', target)]
        dedicated = ok(*base, '-C', 'HY2_HOP', *target)
        if dedicated:
            rules += [('PREROUTING', jump), ('HY2_HOP', target)]
        removed = set()
        for chain, args in rules:
            if ok(*base, '-C', chain, *args):
                run(*base, '-D', chain, *args)
                tx.undo_rules.append(base + ['-A', chain] + args)
                removed.add('-A ' + chain + ' ' + ' '.join(args))
        if dedicated and ok(*base, '-X', 'HY2_HOP'):
            tx.undo_rules.append(base + ['-N', 'HY2_HOP'])
            removed.add(':HY2_HOP - [0:0]')
        saved = Path('/etc/iptables/rules.' + suffix)
        if removed and saved.is_file():
            lines = saved.read_text().splitlines(keepends=True)
            kept = [line for line in lines if line.strip() not in removed]
            if len(kept) != len(lines):
                tx.save(saved)
                write(saved, ''.join(kept), saved.stat().st_mode & 0o777, saved.stat().st_gid)

def install_core(tx, tmp, release):
    binary, target = release
    tx.save(BINARY)
    if not BINARY.is_file() or not ok('systemctl', 'cat', SERVICE):
        tx.save(CONF, UNIT, TEMPLATE)
        run('bash', installer(tmp), '--local', binary)
        run('systemctl', 'daemon-reload')
    else:
        write(BINARY, binary.read_bytes(), 0o755)
    require(version(BINARY) == target, '安装后的内核版本不匹配')


def update(tmp):
    require(BINARY.is_file() and CONF.is_file() and ok('systemctl', 'cat', SERVICE),
            '未检测到完整安装，请选择安装 → 重新配置')
    release = fetch_binary(tmp, skip_identical=True)
    if release is None:
        print('已是最新版，内核 SHA-256 一致，已跳过重装和重启。')
        return
    with mutation(), Transaction() as tx:
        tx.save(CONF, STATE)
        tx.restart = True
        install_core(tx, tmp, release)
        if tx.running:
            run('systemctl', 'restart', SERVICE)
            wait_service(None)
    print('内核更新完成，已保留配置和服务启停状态。')


def apply_config(tmp, config, meta, fresh=False, install=False, new_cert=False, recovery=None):
    if listen(config)[2]:
        if not shutil.which('nft') and not (shutil.which('iptables') and shutil.which('ip6tables')):
            install_packages('nftables')
        if not install:
            require(version(BINARY) >= (2, 14, 0), '请先通过菜单 6 更新内核，再使用原生端口范围')
    if not meta['IPS']:
        meta['IPS'] = choose_addresses([])
    cert, key = certificate(config, meta)
    legacy = meta.pop('legacy', None)
    # 保留旧版 ACME 的专用部署路径，以便已有的续期任务继续生效。
    stem = meta['DOMAIN'] if meta['CERT_TYPE'] == 'acme' else meta['CERT_TYPE']
    require(meta['CERT_TYPE'] in ('self', 'custom', 'acme'), '未知证书类型')
    cert_path = CERTS / (stem + '.crt')
    key_path = CERTS / (stem + '.key')
    if not new_cert and meta['CERT_TYPE'] == 'acme':
        old_cert = Path(config['tls']['cert'])
        old_key = Path(config['tls']['key'])
        if old_cert.parent == old_key.parent == CERTS:
            cert_path, key_path = old_cert, old_key
    if not new_cert and Path(config['tls']['cert']).parent == Path('/root'):
        print('旧版证书将复制到专用目录。如需自动续期，请通过菜单 4 → 3 重新设置 ACME。')
    config['tls'].update(cert=str(cert_path), key=str(key_path))
    server = yaml_text(config)
    clients = client_files(config, meta, cert)
    release = fetch_binary(tmp) if install else None
    with mutation(), Transaction() as tx:
        if install or not CONF.is_file() or yaml.safe_load(CONF.read_text()).get('listen') != config.get('listen'):
            check_ports(*listen(config)[1:])
        for path in (BASE, CERTS, CLIENT):
            tx.save_dir(path)
        tx.save(CONF, STATE, cert_path, key_path, CRON, RESTORE)
        if install:
            tx.restart = True
            install_core(tx, tmp, release)
        _, _, gid = service_identity()
        directory(BASE, gid)
        directory(CERTS, gid)
        directory(CLIENT)
        write(cert_path, cert, 0o640, gid)
        write(key_path, key, 0o640, gid)
        if recovery is not None and yaml.safe_load(CONF.read_text()) == config:
            server = CONF.read_bytes()
        write(CONF, server, 0o640, gid)
        check_readable(config)
        should_run = tx.running or fresh
        if recovery is not None:
            should_run = recovery.get('running') is not False
        tx.restart = should_run or tx.restart
        remove_old_rules(tx, legacy)
        if should_run:
            run('systemctl', 'restart', SERVICE)
            wait_service(config)
        if new_cert:
            renewal(config, meta)
            if should_run:
                wait_service(config)
        elif meta['CERT_TYPE'] == 'acme' and CRON.is_file() and '-n /run/hysteria-manager.lock' in CRON.read_text():
            schedule_renewal(meta['DOMAIN'])
        if recovery is not None:
            run('systemctl', 'enable' if recovery.get('enabled') is not False else 'disable', SERVICE)
            if meta['CERT_TYPE'] == 'acme':
                if (ACME_ROOT / meta['DOMAIN'] / 'acme.sh').is_file():
                    schedule_renewal(meta['DOMAIN'])
                else:
                    note('ACME 工具缺失，请通过 4 → 3 恢复续期。')
        elif fresh:
            run('systemctl', 'enable', SERVICE)
        if install and RESTORE.exists():
            RESTORE.unlink()
        record_certificates(meta, cert_path, key_path)
        write_clients(tx, meta, clients)
        write(STATE, data_text(meta))
    print('服务已通过 UDP 监听检查。' if should_run else '服务保持停止，下次启动生效。')
    print('客户端配置已同步到', CLIENT)


def install_menu(tmp):
    legacy = None
    fresh = not CONF.exists()
    if not fresh:
        missing = not BINARY.is_file() or not ok('systemctl', 'cat', SERVICE)
        choice = menu('检测到已有配置', [
            ('1', '按原配置恢复安装' if missing else '仅更新内核'),
            ('2', '备份并重新配置'),
            None,
            ('3', '取消'),
        ], default='1')
        if choice == '1':
            if missing:
                config, meta = load_existing()
                recovery = read_old_state(RESTORE)
                if not recovery:
                    note('缺少原启停记录，恢复后默认启动并开启自启。')
                apply_config(tmp, config, meta, install=True, recovery=recovery)
                show()
            else:
                update(tmp)
            return
        if choice != '2':
            return
        if (CLIENT / 'url.txt').exists() or STATE.exists():
            existing = legacy_info(yaml.safe_load(CONF.read_text()))
            legacy = existing.get('legacy')
    config = {'listen': ':443', 'quic': QUIC}
    meta = {'legacy': legacy}
    if not fresh:
        managed = read_old_state().get('MANAGED')
        if isinstance(managed, dict):
            meta['MANAGED'] = managed
    pick_ports(config)
    config['auth'] = {'type': 'password', 'password': password()}
    set_site(config)
    set_obfs(config, choose_obfs())
    set_mode(config, confirm('优先使用 IPv4？', default=True))
    meta['IPS'] = choose_addresses([])
    choose_cert(config, meta, tmp)
    apply_config(tmp, config, meta, fresh=fresh, install=True, new_cert=True)
    show()


def edit_share_links(config, meta):
    if meta['CERT_TYPE'] != 'self':
        print('  当前链接使用域名验证，已省略')
        print('  insecure 和 pinSHA256。')
        if config.get('obfs'):
            print('  如需去掉混淆参数，请在菜单 4 → 5 关闭混淆。')
        return
    meta['SHORT_LINK'] = choose_short_link(config, meta.get('SHORT_LINK', False))
    if not meta['IPS']:
        meta['IPS'] = choose_addresses([])
    files = refresh_clients(config, meta, links_only=True)
    print('\n  ' + paint('分享链接已更新', GREEN))
    print('  需要使用新格式时，请重新导入。')
    print(files['url.txt'], end='')


def refresh_clients(config, meta, links_only=False):
    files = client_files(config, meta, Path(config['tls']['cert']).read_bytes())
    names = ('url.txt', 'url-nohop.txt') if links_only else files.keys()
    with mutation(), Transaction() as tx:
        tx.save_dir(CLIENT)
        tx.save(STATE)
        directory(CLIENT)
        if 'MANAGED' not in meta:
            # 旧版首次只修改分享格式时，也要保留其余已生成文件的归属。
            meta['MANAGED'] = {}
            for path in managed_files(config):
                if path.parent == CERTS:
                    record_certificates(meta, path)
                else:
                    meta['MANAGED'][str(path)] = file_digest(path)
        write_clients(tx, meta, {name: files[name] for name in names}, links_only)
        write(STATE, data_text(meta))
    return files


def edit(tmp):
    config, meta = load_existing()
    obfs_enabled = bool(config.get('obfs'))
    ipv4_first = any(x.get('name') == 'direct_v4_first' for x in config.get('outbounds', []))
    _, number, span = listen(config)
    port_label = str(number) + (' + 跳跃' if span else '')
    kind = meta['CERT_TYPE']
    cert = {'self': '自签证书', 'custom': '自定义', 'acme': 'ACME'}[kind]
    link = '域名校验'
    if kind == 'self':
        link = '精简版' if meta['SHORT_LINK'] else '完整版'
    choice = menu('修改配置', [
        ('1', '修改端口', paint(port_label, CYAN)),
        ('2', '修改密码'),
        ('3', '更换证书', cert),
        ('4', '修改伪装网站'),
        None,
        ('5', '设置混淆', switch_status(obfs_enabled)),
        ('6', '切换 IPv4 优先', switch_status(ipv4_first)),
        None,
        ('7', '修改节点 IP / 重新生成'),
        ('8', '分享链接格式', paint(link, CYAN)),
        None,
        ('0', '退出'),
    ])
    if choice == '1':
        pick_ports(config)
    elif choice == '2':
        config['auth']['password'] = password()
    elif choice == '3':
        choose_cert(config, meta, tmp)
    elif choice == '4':
        old_site = config.get('masquerade')
        set_site(config)
        if config.get('masquerade') == old_site:
            note('已保留当前伪装网站。')
            return
    elif choice == '5':
        enabled = choose_obfs(obfs_enabled)
        if enabled == obfs_enabled:
            print('  已保留当前混淆设置。')
            return
        set_obfs(config, enabled)
    elif choice == '6':
        set_mode(config, not ipv4_first)
    elif choice == '7':
        meta['IPS'] = choose_addresses(meta['IPS'])
        refresh_clients(config, meta)
        note('节点地址已更新，请重新导入链接。')
        show()
        return
    elif choice == '8':
        edit_share_links(config, meta)
        return
    else:
        return
    apply_config(tmp, config, meta, new_cert=choice == '3')
    show()


def show():
    require((CLIENT / 'url.txt').is_file(), '缺少客户端配置，请选择修改配置 → 7 重新生成')
    for name, label in (('url.txt', '节点分享链接'), ('surge.txt', 'Surge 节点')):
        path = CLIENT / name
        if path.is_file():
            print('\n  ' + paint(label, CYAN) + '  ' + paint(name, DIM))
            print(path.read_text(), end='\n')
    print('  配置目录  ' + paint(str(CLIENT), CYAN))


def manage():
    print()
    note('开机自启：随 VPS 自动启动。')
    action = menu('服务管理', [
        ('1', '启动服务'),
        ('2', '停止服务'),
        ('3', '重启服务'),
        None,
        ('4', '切换开机自启'),
        None,
        ('0', '退出'),
    ], status=service_status())
    with mutation():
        service_action(action)


def service_action(action):
    if action == '4':
        enabled = ok('systemctl', 'is-enabled', '--quiet', SERVICE)
        run('systemctl', 'disable' if enabled else 'enable', SERVICE)
        print('开机自启已关闭' if enabled else '开机自启已启用')
    elif action in ('1', '2', '3'):
        run('systemctl', {'1': 'start', '2': 'stop', '3': 'restart'}[action], SERVICE)
        if action != '2':
            wait_service(None)
        print('操作成功')


def uninstall(tmp):
    if not confirm('卸载服务和内核？', danger=True):
        return
    print('  ' + paint('清理服务配置及可识别的证书和客户端文件，保留其他文件。', YELLOW))
    purge = confirm('同时删除这些文件？', danger=True)
    script = installer(tmp)
    legacy = None
    config = {}
    if CONF.is_file():
        try:
            config = yaml.safe_load(CONF.read_text())
            legacy = legacy_info(config).get('legacy')
        except (ValueError, KeyError, TypeError, AttributeError, yaml.YAMLError):
            note('原配置无法识别，将保留无法确认归属的证书和旧端口规则。')
            config = {}
    with mutation(), Transaction() as tx:
        tx.save(BINARY, UNIT, TEMPLATE, CRON, RESTORE)
        if purge:
            cleanup = managed_files(config)
            for path in (CERTS, CLIENT):
                tx.save_dir(path)
            tx.save(CONF, STATE, *cleanup)
        elif CONF.is_file() and not RESTORE.exists():
            write(RESTORE, data_text({'running': tx.running, 'enabled': tx.enabled}))
        tx.restart = True
        if tx.enabled:
            run('systemctl', 'disable', SERVICE)
        if tx.running:
            run('systemctl', 'stop', SERVICE)
        remove_old_rules(tx, legacy)
        run('bash', script, '--remove')
        require(not any(p.exists() for p in (BINARY, UNIT, TEMPLATE)), '卸载未完成')
        if CRON.is_file():
            CRON.unlink()
        if purge:
            for path in [CONF, STATE, RESTORE] + cleanup:
                if path.exists():
                    path.unlink()
            for path in (CERTS, CLIENT):
                if path.is_dir() and not any(path.iterdir()):
                    path.rmdir()
                elif path.is_dir():
                    note('保留其他文件：' + str(path))
    print('卸载完成。备份与 ACME 账户资料保留。')


def main():
    global initial_snapshot
    with tempfile.TemporaryDirectory() as tmp:
        action = menu('管理菜单', [
            ('1', '安装或重新配置'),
            ('2', '卸载 Hysteria 2'),
            None,
            ('3', '服务管理'),
            ('4', '修改配置'),
            ('5', '查看节点与分享链接'),
            ('6', '仅更新内核'),
            None,
            ('0', '退出'),
        ], danger='2', status=service_status())
        if action in ('1', '2', '4', '6'):
            initial_snapshot = snapshot()
            {'1': install_menu, '2': uninstall, '4': edit, '6': update}[action](Path(tmp))
        elif action == '3':
            manage()
        elif action == '5':
            show()
        else:
            require(action == '0', '无效选项')


def interrupted(signum, frame):
    raise KeyboardInterrupt()


# 内置安装器，与中文菜单一起发布。
INSTALLER_SOURCE = r'''#!/usr/bin/env bash
#
# install_server.sh - Hysteria 2 server installer, revised for Hysteria2-install.
# SPDX-License-Identifier: MIT
# Copyright (c) 2023 Aperture Internet Laboratory
#
# 以 root 运行 bash install_server.sh --help 查看用法。
set -euo pipefail
umask 077
export LC_ALL=C

BINARY=/usr/local/bin/hysteria
UNIT_DIR=/etc/systemd/system
SERVICE=hysteria-server.service
UNIT=$UNIT_DIR/$SERVICE
TEMPLATE=$UNIT_DIR/hysteria-server@.service
CONFIG=/etc/hysteria/config.yaml
RELEASES=https://github.com/HyNetworks/hysteria/releases
MANIFEST_2140=ab844879a3323b948c2fcd338c4d06a888255e44963b985ac98cd4b32e8a5627
VERSION_RE='^v2\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-?[a-zA-Z][a-zA-Z0-9.-]*)?$'

action=install
force=0
local_file=
version=
arch=${ARCHITECTURE:-}
use_systemd=1
service_user=${HYSTERIA_USER:-}
service_home=${HYSTERIA_HOME_DIR:-}
service_group=
work=
stage=
transaction=0
created_user=0
restore_boot=
restore_running=0
declare -a active_units=() changed=() created_dirs=()

die() {
    printf '错误：%s\n' "$1" >&2
    exit "${2:-1}"
}

usage() {
    cat <<'HELP'
Hysteria 2 服务安装器
  bash install_server.sh                  安装或升级到最新稳定版
  bash install_server.sh --check          检查是否有新版本（-c）
  bash install_server.sh --version v2.14.0  安装指定版本
  bash install_server.sh --local 文件     安装可信的本地内核（-l）
  bash install_server.sh --force          强制重装（-f，可与指定版本或本地文件合用）
  bash install_server.sh --remove         卸载默认服务及内核，保留配置、证书和账号
  bash install_server.sh --help           查看帮助（-h）

首次安装只生成示例配置，配置完成后再手动启动服务。
升级仅重启原来正在运行的服务。其他实例使用共享内核时停止卸载。
HELP
}

parse_arguments() {
    while (( $# )); do
        case $1 in
            -c|--check)
                [[ $action != remove ]] || die '--check 与 --remove 冲突' 22
                action=check ;;
            --remove)
                [[ $action != check ]] || die '--remove 与 --check 冲突' 22
                action=remove ;;
            -f|--force) force=1 ;;
            -h|--help) usage; exit 0 ;;
            -l|--local)
                [[ -z $local_file && -n ${2:-} && $2 != -* ]] || die '--local 需要一个本地文件路径' 22
                local_file=$2
                shift ;;
            --version)
                [[ -z $version && ${2:-} =~ $VERSION_RE ]] || die '请指定一个有效版本，例如 v2.14.0' 22
                version=$2
                shift ;;
            *) die "未知参数：$1" 22 ;;
        esac
        shift
    done
    if [[ $action != install && ( -n $version || -n $local_file || $force == 1 ) ]]; then
        die '--check 和 --remove 均不能与安装参数合用' 22
    fi
    [[ -z $version || -z $local_file ]] || die '--local 和 --version 不能合用' 22
}

require_permissions() {
    if (( EUID == 0 )) || [[ $action == check || ${FORCE_NO_ROOT:-} == 1 ]]; then
        return
    fi
    command -v sudo >/dev/null || die '请以 root 身份运行。' 13
    [[ -f $0 && -r $0 ]] || die '请保存脚本到本地，再以 root 身份运行。' 13
    local key
    local -a settings=()
    for key in ARCHITECTURE OPERATING_SYSTEM HYSTERIA_USER HYSTERIA_HOME_DIR FORCE_NO_SYSTEMD PACKAGE_MANAGEMENT_INSTALL; do
        if [[ -n ${!key:-} ]]; then
            settings+=("$key=${!key}")
        fi
    done
    exec sudo env "${settings[@]}" bash -- "$0" "$@"
}

check_environment() {
    [[ ${OPERATING_SYSTEM:-$(uname -s)} == [Ll]inux ]] || die '仅支持 Linux。'
    if [[ $action != check ]]; then
        case ${FORCE_NO_SYSTEMD:-0} in
            2) use_systemd=0 ;;
            1) ;;
            0) [[ -d /run/systemd/system ]] || die '当前系统未运行 systemd。' ;;
            *) die 'FORCE_NO_SYSTEMD 仅支持 0、1 或 2。' ;;
        esac
        if (( use_systemd )); then
            command -v systemctl >/dev/null || die '缺少 systemctl。'
        fi
        command -v flock >/dev/null || die '请安装 util-linux 以提供 flock。'
        exec 9>/run/hysteria-server-install.lock
        flock -n 9 || die '另一次安装或卸载正在运行。'
    fi
    if [[ $action == install ]]; then
        command -v sha256sum >/dev/null || die '请安装 coreutils 以提供 sha256sum。'
        if [[ -n $local_file ]]; then
            [[ -s $local_file && -f $local_file && -r $local_file ]] || die '本地内核文件不存在、为空或不可读。'
            return
        fi
        detect_arch
    fi
    if [[ $action != remove ]] && ! command -v curl >/dev/null; then
        (( EUID == 0 )) || die '请先安装 curl 和 ca-certificates。'
        if [[ -n ${PACKAGE_MANAGEMENT_INSTALL:-} ]]; then
            local -a pkg
            read -r -a pkg <<<"$PACKAGE_MANAGEMENT_INSTALL"
            "${pkg[@]}" curl ca-certificates
        elif command -v apt-get >/dev/null; then
            apt-get update
            apt-get install -y --no-install-recommends curl ca-certificates
        elif command -v dnf >/dev/null; then
            dnf install -y curl ca-certificates
        elif command -v yum >/dev/null; then
            yum install -y curl ca-certificates
        elif command -v zypper >/dev/null; then
            zypper --non-interactive install curl ca-certificates
        elif command -v pacman >/dev/null; then
            pacman -S --needed --noconfirm curl ca-certificates
        else
            die '请先安装 curl 和 ca-certificates。'
        fi
    fi
}

detect_arch() {
    case ${arch:-$(uname -m)} in
        x86_64|amd64) arch=amd64 ;;
        i386|i486|i586|i686|386) arch=386 ;;
        armv5tel|armv5) arch=armv5 ;;
        armv6l|armv7|armv7l|arm) arch=arm ;;
        armv8|arm64|aarch64) arch=arm64 ;;
        mips|mips64|mips64le|mipsel|mipsle) arch=mipsle ;;
        loongarch64|loong64) arch=loong64 ;;
        s390x|riscv64) arch=${arch:-$(uname -m)} ;;
        amd64-avx|mipsle-sf) ;;
        *) die "没有匹配的 Linux 发布包：${arch:-$(uname -m)}" 8 ;;
    esac
}

fetch() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 180 --retry 3 --retry-delay 2 "$@"
}

latest_version() {
    local url tag
    url=$(fetch -I -o /dev/null -w '%{url_effective}' "$RELEASES/latest") || die '获取最新版本失败。' 11
    if [[ $url =~ ^https://github\.com/(HyNetworks|apernet)/hysteria/releases/tag/app(/|%2[Ff])(v2\.[0-9]+\.[0-9]+)$ ]]; then
        tag=${BASH_REMATCH[3]}
        printf '%s\n' "$tag"
    else
        die '无法识别最新稳定版本，请稍后重试。' 11
    fi
}

binary_version() {
    local output tag
    output=$("$1" version 2>/dev/null) || return 1
    tag=$(awk '$1 == "Version:" {print $2}' <<<"$output")
    [[ $tag =~ $VERSION_RE ]] || return 1
    printf '%s\n' "$tag"
}

# 远端 latest 是稳定版本。相同数字版本的预发布版排在正式版之前。
is_older() {
    local current=$1 latest=$2 base first
    base=${current#v}
    base=v${base%%[a-zA-Z]*}
    base=${base%-}
    if [[ $base == "$latest" ]]; then
        [[ $current != "$latest" ]]
        return
    fi
    first=$(printf '%s\n' "$base" "$latest" | sort -V | head -n 1)
    [[ $first == "$base" ]]
}

digest() {
    local result
    result=$(sha256sum <"$1") || return 1
    printf '%s\n' "${result%% *}"
}

fetch_manifest() {
    local name="hysteria-linux-$arch" manifest="$work/hashes.txt"
    fetch -o "$manifest" "$RELEASES/download/app/$version/hashes.txt"
    if [[ $version == v2.14.0 ]]; then
        [[ $(digest "$manifest") == "$MANIFEST_2140" ]] || die 'v2.14.0 发布清单校验失败。'
    fi
    expected=$(awk -v name="$name" '
        { sub(/^\*/, "", $2); sub(/^build\//, "", $2) }
        $2 == name && NF == 2 { print $1 }
    ' "$manifest")
    [[ $expected =~ ^[a-f0-9]{64}$ ]] || die '清单中没有唯一匹配的内核摘要。'
}

check_updates() {
    local latest current
    latest=$(latest_version)
    if [[ ! -e $BINARY ]]; then
        printf '尚未安装，可用版本 %s。\n' "$latest"
        return
    fi
    current=$(binary_version "$BINARY") || die '无法读取当前版本，请检查已有内核。'
    if is_older "$current" "$latest"; then
        printf '发现更新：%s → %s\n' "$current" "$latest"
    elif [[ $current == "$latest" ]]; then
        printf '已是最新稳定版 %s。\n' "$current"
    else
        printf '本地版本 %s 高于最新稳定版 %s。\n' "$current" "$latest"
    fi
}

# 只跟踪实际修改的文件。备份失败时不改动目标，恢复失败时保留现场。
save_file() {
    local path=$1
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] || die "目标不是普通文件：$path"
    if [[ -f $path ]]; then
        mkdir -p -- "$work/backup${path%/*}"
        cp -a -- "$path" "$work/backup$path"
    fi
    changed+=("$path")
}

make_directory() {
    local path=$1 mode=$2
    if [[ ! -d $path ]]; then
        mkdir -m "$mode" -- "$path"
        created_dirs+=("$path")
    fi
}

publish() {
    local path=$1
    save_file "$path"
    mv -fT -- "$stage" "$path"
    stage=
    if command -v restorecon >/dev/null && [[ -e /sys/fs/selinux/enforce ]]; then
        restorecon "$path"
    fi
}

remove_file() {
    local path=$1
    if [[ -e $path || -L $path ]]; then
        save_file "$path"
        rm -- "$path"
    fi
}

restart_unit() {
    local unit=$1
    systemctl restart "$unit" || return 1
    sleep 1
    systemctl is-active --quiet "$unit"
}

rollback() {
    local failed=0 path i unit
    printf '操作中断，正在恢复文件和服务状态。\n' >&2
    for ((i=${#changed[@]}-1; i>=0; i--)); do
        path=${changed[i]}
        if [[ -f $work/backup$path ]]; then
            cp -a --remove-destination -- "$work/backup$path" "$path" &&
                cmp -s -- "$work/backup$path" "$path" || failed=1
        else
            rm -f -- "$path" || failed=1
        fi
    done
    if (( use_systemd )); then
        if (( ${#changed[@]} )); then
            systemctl daemon-reload || failed=1
        fi
        case $restore_boot in
            enabled) systemctl enable "$SERVICE" || failed=1 ;;
            enabled-runtime) systemctl enable --runtime "$SERVICE" || failed=1 ;;
        esac
        if (( restore_running )); then
            for unit in "${active_units[@]}"; do
                restart_unit "$unit" || failed=1
            done
        fi
    fi
    if (( created_user )); then
        userdel "$service_user" || failed=1
    fi
    for ((i=${#created_dirs[@]}-1; i>=0; i--)); do
        rmdir -- "${created_dirs[i]}" || failed=1
    done
    return "$failed"
}

finish() {
    local code=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ -n $stage ]]; then
        rm -f -- "$stage"
    fi
    if (( transaction )); then
        if (( code == 0 )); then code=1; fi
        if ! rollback; then
            printf '恢复未完成，请检查服务。备份保存在 %s\n' "$work" >&2
            exit "$code"
        fi
        printf '已回滚本次变更。\n' >&2
    fi
    if [[ -n $work ]]; then
        rm -rf -- "$work"
    fi
    exit "$code"
}

read_active_units() {
    local output unit
    output=$(systemctl list-units --type=service --state=active,activating,reloading \
        --plain --no-pager --no-legend 'hysteria-server*.service')
    while read -r unit _; do
        if [[ $unit == "$SERVICE" || $unit == hysteria-server@?*.service ]]; then
            active_units+=("$unit")
        fi
    done <<<"$output"
}

check_shared_units() {
    local unit output
    for unit in "${active_units[@]}"; do
        [[ $unit == "$SERVICE" ]] || die "实例 $unit 仍在运行，已保留共享内核和服务模板。"
    done
    output=$(systemctl list-unit-files --type=service --no-legend --no-pager 'hysteria-server@*.service')
    while read -r unit _; do
        if [[ $unit == hysteria-server@?*.service ]]; then
            die "仍有实例 $unit 使用共享服务模板，请先处理该实例。"
        fi
    done <<<"$output"
}

# 已有服务以 systemd 的有效设置为准，包含 drop-in 及独立用户组。
resolve_identity() {
    local account home
    if (( use_systemd )) && [[ -f $UNIT ]]; then
        service_user=$(systemctl show -p User --value "$SERVICE")
        service_group=$(systemctl show -p Group --value "$SERVICE")
        service_user=${service_user:-root}
    fi
    service_user=${service_user:-hysteria}
    if account=$(getent passwd "$service_user"); then
        IFS=: read -r _ _ _ _ _ home _ <<<"$account"
        service_home=${service_home:-$home}
        if [[ -z $service_group ]]; then
            service_group=$(id -gn "$service_user")
        fi
    else
        [[ ! -f $UNIT ]] || die "原服务账号 $service_user 不存在，请先恢复账号。"
        [[ $service_user =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || die '服务账号名称无效。'
        service_home=${service_home:-/var/lib/$service_user}
        service_group=$service_user
        local -a group_option=(-U)
        if getent group "$service_group" >/dev/null; then
            group_option=(-g "$service_group")
        fi
        useradd -r -M "${group_option[@]}" -d "$service_home" -s /usr/sbin/nologin "$service_user"
        created_user=1
    fi
    getent group "$service_group" >/dev/null || die "找不到服务用户组 $service_group。"
    [[ $service_home == /* && $service_home != *$'\n'* ]] || die '服务工作目录必须为绝对路径。'
    if [[ ! -d $service_home && ! -f $UNIT ]]; then
        make_directory "$service_home" 0750
        chown -- "$service_user:$service_group" "$service_home"
    fi
}

install_example() {
    if [[ -e $CONFIG || -L $CONFIG ]]; then
        [[ -f $CONFIG ]] || die "已有配置文件不可用：$CONFIG"
        return 0
    fi
    make_directory "${CONFIG%/*}" 0755
    stage=$(mktemp "$CONFIG.tmp.XXXXXXXX")
    local password
    password=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
    [[ $password =~ ^[0-9a-f]{48}$ ]] || die '随机密码生成失败。'
    cat >"$stage" <<EOF
# 启动前请将占位域名和邮箱改成自己的信息。
listen: :443
acme:
  domains:
    - your.domain.net
  email: your@email.com
auth:
  type: password
  password: "$password"
masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true
EOF
    chown "root:$service_group" "$stage"
    chmod 0640 "$stage"
    publish "$CONFIG"
}

install_unit() {
    local path=$1 name=$2
    if [[ -e $path || -L $path ]]; then
        [[ -f $path ]] || die "已有服务文件不可用：$path"
        return 0
    fi
    stage=$(mktemp "$path.tmp.XXXXXXXX")
    cat >"$stage" <<EOF
[Unit]
Description=Hysteria Server Service ($name.yaml)
After=network.target

[Service]
Type=simple
ExecStart=$BINARY server --config ${CONFIG%/*}/$name.yaml
WorkingDirectory=$service_home
User=$service_user
Group=$service_group
Environment=HYSTERIA_LOG_LEVEL=info
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$stage"
    publish "$path"
}

install_server() {
    local current='' candidate expected actual unit
    if [[ -f $BINARY ]]; then
        if ! current=$(binary_version "$BINARY"); then
            [[ $force == 1 ]] || die '已有内核版本无法识别，请检查是否为旧版，确认后可用 --force 修复。'
        fi
    fi
    if [[ -n $local_file ]]; then
        candidate=$local_file
        expected=$(digest "$candidate")
    else
        if [[ -z $version ]]; then
            version=$(latest_version)
            if [[ -n $current && $version != "$current" ]] && ! is_older "$current" "$version"; then
                printf '当前版本 %s 高于最新稳定版 %s，已保留。\n' "$current" "$version"
                return 0
            fi
        fi
        fetch_manifest
        candidate=$work/hysteria
    fi
    if [[ -n $current && $force == 0 && -f $CONFIG && ( $use_systemd == 0 || ( -f $UNIT && -f $TEMPLATE ) ) ]]; then
        if [[ $(digest "$BINARY") == "$expected" && ( -z $version || $current == "$version" ) ]]; then
            printf '内核版本 %s 和摘要均相同，已跳过重装。\n' "$current"
            return 0
        fi
    fi
    if [[ -z $local_file ]]; then
        fetch -o "$candidate" "$RELEASES/download/app/$version/hysteria-linux-$arch"
    fi
    transaction=1
    make_directory "${BINARY%/*}" 0755
    stage=$(mktemp "$BINARY.tmp.XXXXXXXX")
    install -m 0700 -- "$candidate" "$stage"
    [[ $(digest "$stage") == "$expected" ]] || die '内核 SHA-256 校验失败。'
    actual=$(binary_version "$stage") || die '无法运行新内核或版本不属于 Hysteria 2。'
    [[ -z $version || $actual == "$version" ]] || die '发布版本与实际内核版本不一致。'
    if (( use_systemd )); then
        read_active_units
    fi
    if [[ ! -f $CONFIG || ( $use_systemd == 1 && ( ! -f $UNIT || ! -f $TEMPLATE ) ) ]]; then
        resolve_identity
    fi
    chmod 0755 "$stage"
    publish "$BINARY"
    install_example
    if (( use_systemd )); then
        install_unit "$UNIT" config
        install_unit "$TEMPLATE" '%i'
        systemctl daemon-reload
        restore_running=1
        for unit in "${active_units[@]}"; do
            restart_unit "$unit" || die "服务 $unit 重启失败。"
        done
    fi
    transaction=0
    printf 'Hysteria %s 安装完成。\n' "$actual"
    if (( use_systemd && ! ${#active_units[@]} )); then
        printf '查看配置 %s，确认后可运行 systemctl start %s。\n' "$CONFIG" "$SERVICE"
    fi
}

remove_server() {
    local boot
    if (( use_systemd )); then
        read_active_units
        check_shared_units
        boot=not-found
        if [[ -e $UNIT ]]; then
            if ! boot=$(systemctl is-enabled "$SERVICE" 2>/dev/null); then
                case $boot in
                    disabled|static|indirect|masked|masked-runtime) ;;
                    *) die '无法确认开机自启状态，已中止卸载。' ;;
                esac
            fi
        fi
    fi
    transaction=1
    if (( use_systemd )); then
        case $boot in
            enabled)
                restore_boot=$boot
                systemctl disable "$SERVICE" ;;
            enabled-runtime)
                restore_boot=$boot
                systemctl disable --runtime "$SERVICE" ;;
        esac
        if (( ${#active_units[@]} )); then
            restore_running=1
            systemctl stop "$SERVICE"
        fi
        remove_file "$UNIT"
        remove_file "$TEMPLATE"
        systemctl daemon-reload
    fi
    remove_file "$BINARY"
    transaction=0
    printf '卸载完成，保留配置、证书和服务账号。\n'
}

main() {
    parse_arguments "$@"
    require_permissions "$@"
    check_environment
    if [[ $action == check ]]; then
        check_updates
        return 0
    fi
    work=$(mktemp -d /var/tmp/hysteria-install.XXXXXXXX)
    trap finish EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $action == remove ]]; then
        remove_server
    else
        install_server
    fi
}

main "$@"
'''


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit('操作已取消')
    except yaml.YAMLError:
        sys.exit('YAML 格式错误，无法解析配置。')
    except (ValueError, KeyError, TypeError, AttributeError, RuntimeError, OSError,
            subprocess.CalledProcessError) as error:
        sys.exit('操作失败：' + str(error))
PYTHON

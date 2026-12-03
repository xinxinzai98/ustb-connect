#!/usr/bin/env python3
"""Opt-in native IPv6 settings, run interactively by the owner; never performs mv6."""
import argparse
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

# The GUI starts this file with -I; explicitly allow only its own sibling module.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from keeper import HOME, GuardPause, Transport, atomic_json, ipv6, ipv6_configuration, network_options, network_service, read_json, read_policy, set_address_policy


def location():
    return subprocess.check_output(['/usr/sbin/networksetup', '-getcurrentlocation'], text=True, timeout=5).strip()


def apply_network(service, mode, address=None, prefix=None, gateway=None):
    args = ['/usr/bin/sudo', '-n', '/usr/sbin/networksetup']
    if mode == 'auto':
        args += ['-setv6automatic', service]
    elif mode == 'fixed' and ipaddress.IPv6Address(address).is_global and 0 < prefix <= 128:
        args += ['-setv6manual', service, ipv6(address), str(prefix), str(ipaddress.IPv6Address(gateway))]
    else:
        raise ValueError('无效的系统 IPv6 设置')
    subprocess.run(args, check=True, timeout=20)


def configure(home, mode, address=None):
    home = Path(home)
    if os.getuid() == 0:
        raise ValueError('请由原 Mac 用户运行，不要以 root 运行整个工具')
    policy = read_policy(home / 'policy.json', require_enrollment=False)
    receipt_path = home / 'original-ipv6.json'
    report_path = home / 'address-settings.json'
    with (home / 'address-settings.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('已有 IPv6 设置正在进行，请先处理原来的窗口')
        receipt = read_json(receipt_path, {})
        if mode == 'fixed':
            options = network_options(home)
            address = ipv6(address)
            if address not in options['candidates']:
                raise ValueError('只能选择本机已有的非临时 IPv6，不能填写其他设备地址')
            Transport(policy, False).campus(Transport(policy, False).context(False)['local4'])
            if options['systemIpv6']['mode'] != 'Automatic':
                if not (receipt.get('active') and options['systemIpv6']['mode'] == 'Manual'
                        and options['systemIpv6']['address'] == receipt.get('fixed_ipv6')
                        and options['service'] == receipt.get('service') and options['location'] == receipt.get('location')):
                    raise ValueError('系统已有其他 IPv6 配置，未覆盖；请先核对系统设置')
            service = options['service']
            original = receipt if receipt.get('active') else {
                'owner_uid': os.getuid(), 'original_mode': 'Automatic', 'service': service,
                'location': options['location'], 'interface': options['interface'], 'active': False}
            desired = {**original, 'fixed_ipv6': address, 'prefix': options['prefixLength'], 'gateway': options['gateway']}
        elif mode == 'auto':
            if not receipt or receipt.get('owner_uid') != os.getuid() or receipt.get('original_mode') != 'Automatic':
                raise ValueError('缺少本工具原始设置记录，未覆盖系统配置')
            service = network_service(policy['interface'])
            if service != receipt.get('service') or location() != receipt.get('location'):
                raise ValueError('网络服务或系统网络位置已变化，未覆盖其他配置')
            current = ipv6_configuration(service)
            if current['mode'] != 'Automatic' and not (current['mode'] == 'Manual' and current['address'] == receipt.get('fixed_ipv6')):
                raise ValueError('手动 IPv6 配置已被其他操作改变，未覆盖')
            desired = {**receipt, 'active': False}
        else:
            raise ValueError('地址模式无效')
        atomic_json(report_path, {'status': 'pending', 'mode': mode, 'started_at': int(time.time())})
        applied = False
        committed = False
        previous_system_manual = (options['systemIpv6']['mode'] == 'Manual' if mode == 'fixed' else current['mode'] == 'Manual')
        try:
            print('本操作只修改当前网络服务的 IPv6；不会切换 Wi-Fi、修改 IPv4/DNS/代理或提交校园认证。', flush=True)
            print('网络服务：' + service + ('\n固定地址：' + address if mode == 'fixed' else '\n恢复 IPv6 自动获取'), flush=True)
            print('管理员密码只由本机 sudo 接收，输入时不显示，不会保存。', flush=True)
            subprocess.run(['/usr/bin/sudo', '-v'], check=True)
            # Revalidate after the administrator dialog; it may have stayed open during a network change.
            if mode == 'fixed':
                fresh = network_options(home)
                if any(fresh[key] != options[key] for key in ('service', 'location', 'gateway', 'prefixLength')) or address not in fresh['candidates'] or fresh['systemIpv6'] != options['systemIpv6']:
                    raise RuntimeError('授权期间网络设置已变化，未修改系统配置')
                Transport(policy, False).campus(Transport(policy, False).context(False)['local4'])
            elif network_service(policy['interface']) != service or location() != receipt['location'] or ipv6_configuration(service) != current:
                raise RuntimeError('授权期间网络设置已变化，未修改系统配置')
            # Preserve the original automatic configuration before the first system change.
            if mode == 'fixed':
                atomic_json(receipt_path, desired)
                applied = True
                apply_network(service, 'fixed', address, desired['prefix'], desired['gateway'])
            else:
                applied = True
                apply_network(service, 'auto')
            if mode == 'fixed':
                verified = False
                for _ in range(6):
                    try:
                        options = network_options(home)
                        verified = (options['systemIpv6']['mode'] == 'Manual'
                                    and options['defaultIpv6'] == address and address in options['candidates'])
                    except (GuardPause, ValueError, RuntimeError, OSError, subprocess.SubprocessError):
                        verified = False
                    if verified:
                        break
                    time.sleep(1)
                if not verified:
                    raise RuntimeError('系统默认出站地址尚未匹配固定地址，已请求恢复原设置')
            elif ipv6_configuration(service)['mode'] != 'Automatic':
                raise RuntimeError('IPv6 自动配置未确认，保留原固定模式')
            set_address_policy(home, mode, address)
            committed = True
            desired['active'] = mode == 'fixed'
            atomic_json(receipt_path, desired)
            atomic_json(report_path, {'status': 'completed', 'mode': mode, 'fixed_ipv6': address if mode == 'fixed' else None,
                                      'finished_at': int(time.time()), 'network_selection_verified': True, 'association_requests': 0})
            print('地址设置已确认。校园认证由原后台按保护规则维护，本步骤没有提交 mv6。', flush=True)
        except BaseException:
            rollback = not applied
            if applied and not committed:
                try:
                    if previous_system_manual and receipt.get('active'):
                        apply_network(service, 'fixed', receipt['fixed_ipv6'], receipt['prefix'], receipt['gateway'])
                    else:
                        apply_network(service, 'auto')
                    rollback = True
                    if receipt:
                        atomic_json(receipt_path, receipt)
                except (OSError, subprocess.SubprocessError):
                    rollback = False
            atomic_json(report_path, {'status': 'failed', 'mode': mode, 'finished_at': int(time.time()),
                                      'rollback_confirmed': rollback, 'policy_committed': committed,
                                      'message': '设置未确认，请查看终端结果；未提交校园认证。'})
            raise


def interrupted(signum, frame):
    raise InterruptedError('设置窗口已中断')


if __name__ == '__main__':
    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    parser = argparse.ArgumentParser()
    parser.add_argument('--home', type=Path, default=HOME)
    parser.add_argument('mode', choices=('auto', 'fixed'))
    parser.add_argument('--address')
    args = parser.parse_args()
    try:
        configure(args.home, args.mode, args.address)
    except (Exception, KeyboardInterrupt) as exc:
        print('设置未完成：' + str(exc), flush=True)
        raise SystemExit(1)

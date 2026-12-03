#!/usr/bin/env python3
"""Per-user Mac maintainer for the campus-published mv6 association flow."""
import argparse
import copy
import fcntl
import hashlib
import ipaddress
import json
import logging
from logging.handlers import RotatingFileHandler
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

HOME = Path.home() / "Library/Application Support/MacMV6Keeper"
LABEL = "com.hive.mac-mv6-keeper"
ECHO6 = "2607:f2d8:1:3c::4"
PORTAL6 = "2001:da8:ad:3212::3"
STATUS_URL = "http://202.204.48.66/drcom/chkstatus?callback=dr1002&jsVersion=4.1&lang=zh"
METRICS = "\n__MV6_METRICS__%{http_code}|%{ssl_verify_result}|%{local_ip}|%{remote_ip}"
TEXT = {
    "Online": "IPv6 外网正常",
    "OtherDeviceBound": "校园登记为其他 IPv6，本机未通过外网验证，已保护暂停",
    "OnlineSharedBinding": "本机 IPv6 外网正常；校园登记另有其他地址，无需改绑",
    "ConfirmingFailure": "正在确认 IPv6 故障，尚未关联",
    "AssociationCooldown": "一小时关联冷却期内",
    "Associated": "已完成本机 mv6 关联并通过公网验证",
    "Paused": "自动维护已暂停",
    "Resumed": "已恢复维护，仍保留账号、其他设备和限次保护",
    "ProbeOnlyNeedsAssociation": "只读检测：本机需要关联，未发送请求",
    "ManualReviewRequired": "请求结果异常或不确定，已停止自动重试",
    "NetworkChanged": "当前网络不符合原校园网络，已暂停",
    "FixedAddressUnavailable": "选定的固定 IPv6 当前不可用，已暂停",
    "FixedSourcePending": "默认出站地址尚未匹配固定 IPv6，已暂停关联",
    "AccountChanged": "校园账号或 IPv4 会话变化，已暂停",
    "CampusSessionChanged": "提交前网络或关联已变化，本轮取消",
    "IPv4Unavailable": "原 IPv4 出口未通过验证，未执行关联",
    "ProbeUnknown": "检测未完成，未据此提交关联",
}


class GuardPause(Exception):
    def __init__(self, status, reason=None, details=None):
        super().__init__(status)
        self.reason = reason
        self.details = details or {}


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(prefix=".mv6-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, ensure_ascii=False, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def read_json(path, default=None):
    path = Path(path)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return copy.deepcopy(default)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("Private user-owned file required")
    return json.loads(path.read_text())


def read_policy(path, require_enrollment=True):
    policy = read_json(path)
    if policy is None:
        raise ValueError("本机 IPv6 维护尚未配置：缺少私有 policy.json。")
    if not isinstance(policy, dict) or policy.get("owner_uid") != os.getuid():
        raise ValueError("IPv6 维护配置的所有者与当前用户不符。")
    if require_enrollment:
        try:
            if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_.-]{0,31}", policy["interface"]):
                raise ValueError
            ipaddress.IPv6Network(policy["prefix"])
            ipaddress.IPv4Network(policy["lan_prefix"])
            ipaddress.IPv4Address(policy["gateway4"])
            ipaddress.IPv4Address(policy["campus_ipv4"])
            if not re.fullmatch(r"[a-f0-9]{64}", policy["uid_hash"]):
                raise ValueError
        except (KeyError, TypeError, ValueError) as exc:
            raise ValueError("私有 policy.json 缺少有效的登记字段，请核对网络范围和账号指纹。") from exc
    return policy


def ipv6(value):
    return str(ipaddress.IPv6Address(value))


def checked_redirect(url, expected):
    uri = urlsplit(url)
    if (uri.scheme != "http" or uri.hostname != "202.204.48.82"
            or uri.port not in (None, 80) or uri.path != "/1.htm"
            or uri.username is not None or uri.password is not None
            or uri.fragment or any(c.isspace() for c in url)):
        raise ValueError("Unexpected campus redirect")
    pairs = parse_qsl(uri.query, keep_blank_values=True)
    if (any(k not in ("mv6", "url") for k, _ in pairs)
            or sum(k == "mv6" for k, _ in pairs) != 1
            or sum(k == "url" for k, _ in pairs) > 1):
        raise ValueError("Unexpected campus redirect fields")
    raw = next(v for k, v in pairs if k == "mv6")
    if ":" in raw:
        address = ipaddress.IPv6Address(raw)
    elif re.fullmatch(r"[0-9a-fA-F]{32}", raw):
        address = ipaddress.IPv6Address(int(raw, 16))
    else:
        raise ValueError("Unexpected IPv6 encoding")
    if address != ipaddress.IPv6Address(expected):
        raise ValueError("Redirect source mismatch")
    return uri, pairs, raw


def retarget(url, original, replacement):
    uri, pairs, raw = checked_redirect(url, original)
    address = ipaddress.IPv6Address(replacement)
    value = address.exploded if ":" in raw else format(int(address), "032x")
    return urlunsplit((uri.scheme, uri.netloc, uri.path,
                      urlencode([(k, value if k == "mv6" else v) for k, v in pairs]), ""))


def parse_addresses(output, prefix):
    owned, preferred = set(), set()
    local4 = None
    for line in output.splitlines():
        fields = line.split()
        if len(fields) < 2:
            continue
        if fields[0] == "inet":
            local4 = fields[1]
        elif fields[0] == "inet6":
            address = ipaddress.IPv6Address(fields[1].split("%", 1)[0])
            if address in prefix and not any(x in fields for x in ("tentative", "duplicated", "dadfailed")):
                owned.add(str(address))
                if "deprecated" not in fields:
                    preferred.add(str(address))
    return local4, owned, preferred


def stable_candidates(output, prefix):
    preferred = parse_addresses(output, prefix)[2]
    return sorted({ipv6(fields[1].split('%', 1)[0])
                   for fields in (line.split() for line in output.splitlines())
                   if len(fields) > 1 and fields[0] == 'inet6' and 'temporary' not in fields
                   and ipv6(fields[1].split('%', 1)[0]) in preferred})


def outbound_ipv6():
    with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as sock:
        sock.connect((ECHO6, 443))
        return ipv6(sock.getsockname()[0])


class Transport:
    def __init__(self, policy, allow_send=False):
        self.policy, self.allow_send = policy, allow_send

    def curl(self, args):
        return subprocess.run([
            "/usr/bin/curl", "--disable", "--noproxy", "*",
            "--connect-timeout", "3", "--max-time", "6",
            "--max-filesize", "16384", "--silent", "--show-error",
        ] + args, capture_output=True, timeout=9)

    def context(self, enforce_fixed=True):
        p = self.policy
        output = subprocess.check_output(["/sbin/ifconfig", p["interface"]], text=True, timeout=4)
        local4, owned, preferred = parse_addresses(output, ipaddress.IPv6Network(p["prefix"]))
        if not local4 or ipaddress.IPv4Address(local4) not in ipaddress.IPv4Network(p["lan_prefix"]):
            raise GuardPause("NetworkChanged", "IPv4AddressMismatch", {"observed_ipv4": local4})
        route = subprocess.check_output(["/sbin/route", "-n", "get", "default"], text=True, timeout=4)
        if not re.search(r"gateway:\s*" + re.escape(p["gateway4"]) + r"\s", route):
            value = re.search(r"gateway:\s*(\S+)", route)
            raise GuardPause("NetworkChanged", "GatewayMismatch", {"observed_gateway": value.group(1) if value else None})
        if not re.search(r"interface:\s*" + re.escape(p["interface"]) + r"\s", route):
            value = re.search(r"interface:\s*(\S+)", route)
            raise GuardPause("NetworkChanged", "InterfaceMismatch", {"observed_interface": value.group(1) if value else None})
        try:
            target = outbound_ipv6()
        except OSError as exc:
            raise GuardPause("NetworkChanged", "NoIPv6Route") from exc
        if target not in preferred:
            raise GuardPause("NetworkChanged", "IPv6SourceNotPreferred",
                             {"selected_ipv6": target, "preferred_ipv6": sorted(preferred), "owned_ipv6": sorted(owned)})
        stable = stable_candidates(output, ipaddress.IPv6Network(p['prefix']))
        mode = p.get('address_mode', 'auto')
        if mode not in ('auto', 'fixed'):
            raise GuardPause('FixedAddressUnavailable', 'InvalidAddressMode')
        if enforce_fixed and mode == 'fixed':
            try:
                fixed = ipv6(p.get('fixed_ipv6', ''))
            except ValueError:
                raise GuardPause('FixedAddressUnavailable', 'InvalidFixedAddress')
            if fixed not in stable:
                raise GuardPause('FixedAddressUnavailable', 'FixedAddressNotLocal', {'fixed_ipv6': fixed})
            if target != fixed:
                raise GuardPause('FixedSourcePending', 'DefaultSourceNotFixed', {'fixed_ipv6': fixed, 'default_source_ipv6': target})
        return {"local4": local4, "target": target, "owned": sorted(owned),
                'address_mode': mode, 'default_source_ipv6': target, 'stable_candidates': stable}

    def campus(self, local4):
        response = self.curl(["-4", "--interface", local4, "--url", STATUS_URL])
        if response.returncode:
            raise RuntimeError("Campus status unavailable")
        text = response.stdout.decode("gb18030")
        match = re.fullmatch(r"\s*dr1002\s*\((\{.*\})\)\s*;*\s*", text, re.S)
        if not match:
            raise ValueError("Unexpected campus status frame")
        data = json.loads(match[1])
        account_hash = hashlib.sha256(str(data.get("uid", "")).encode()).hexdigest()
        if (data.get("result") != 1 or data.get("v4ip") != self.policy["campus_ipv4"]
                or account_hash != self.policy["uid_hash"]):
            raise GuardPause("AccountChanged")
        return ipv6(data.get("v6ip", "::"))

    def echo(self, target):
        response = self.curl([
            "-6", "--interface", target,
            "--resolve", "api6.ipify.org:443:[" + ECHO6 + "]",
            "--write-out", METRICS, "--url", "https://api6.ipify.org",
        ])
        text = response.stdout.decode("ascii", errors="replace")
        body, separator, tail = text.rpartition("\n__MV6_METRICS__")
        metrics = tail.strip().split("|") if separator else []
        ok = False
        if response.returncode == 0 and len(metrics) == 4 and metrics[:2] == ["200", "0"]:
            try:
                ok = (ipv6(body.strip()) == target and ipv6(metrics[2]) == target
                      and not ipaddress.IPv6Address(metrics[3]).ipv4_mapped)
            except ValueError:
                pass
        return ok, {"curl_exit": response.returncode,
                    "http": metrics[0] if metrics else "000",
                    "tls": metrics[1] if len(metrics) > 1 else None}

    def ipv4_ok(self, local4):
        response = self.curl([
            "-4", "--interface", local4, "--output", "/dev/null",
            "--write-out", "%{http_code}|%{ssl_verify_result}",
            "--url", "https://www.baidu.com/",
        ])
        return response.returncode == 0 and response.stdout.strip() == b"200|0"

    def observe_wifi(self):
        output = subprocess.check_output(["/sbin/ifconfig", self.policy["interface"]], text=True, timeout=4)
        prefix = ipaddress.IPv6Network("2000::/3")
        _, _, preferred = parse_addresses(output, prefix)
        sample = {"target": None, "bound": None, "public": False, "ipv4": None,
                  "stable_candidates": stable_candidates(output, prefix)}
        if not preferred:
            return sample, "NoGlobalIPv6"
        try:
            target = outbound_ipv6()
        except OSError:
            return sample, "NoIPv6Route"
        if target not in preferred:
            return sample, "NoWiFiSource"
        sample["target"] = target
        sample["public"], sample["tls_probe"] = self.echo(target)
        return sample, None if sample["public"] else "PublicProbeFailed"

    def sample(self):
        sample = self.context()
        sample["bound"] = self.campus(sample["local4"])
        sample["public"], sample["tls_probe"] = self.echo(sample["target"])
        sample["ipv4"] = self.ipv4_ok(sample["local4"])
        return sample

    def redirect(self, sample):
        response = self.curl([
            "-6", "--interface", sample["target"],
            "--resolve", "login.ustb.edu.cn:80:[" + PORTAL6 + "]",
            "--dump-header", "-", "--output", "/dev/null",
            "--url", "http://login.ustb.edu.cn/1.htm",
        ])
        if response.returncode:
            raise RuntimeError("Published redirect unavailable")
        targets = re.findall(r"(?im)^Location:\s*([^\r\n]+)", response.stdout.decode("iso8859-1"))
        if len(targets) != 1:
            raise ValueError("No unique published redirect")
        checked_redirect(targets[0], sample["target"])
        return targets[0]

    def link(self, url, expected, source, bound_before):
        if not self.allow_send:
            raise PermissionError("Read-only transport")
        if ipaddress.IPv6Address(expected) not in ipaddress.IPv6Network(self.policy["prefix"]):
            raise ValueError("Association outside enrolled campus prefix")
        checked_redirect(url, expected)
        current = self.context()
        if current["target"] != source or self.campus(current["local4"]) != bound_before:
            raise GuardPause("CampusSessionChanged")
        response = self.curl(["-4", "--interface", current["local4"],
                              "--output", "/dev/null", "--url", url])
        if response.returncode:
            raise RuntimeError("Association outcome unknown")


class Controller:
    """NAS guard pattern adapted to a Mac's actual outgoing source, without router changes."""
    def __init__(self, transport, state, save, enabled=True, settle=time.sleep):
        self.transport, self.state, self.save = transport, state, save
        self.enabled, self.settle = enabled, settle

    def result(self, status, sample=None):
        for key in ("error_class", "guard_reason", "guard_context", "wifi_only", "wifi_ipv6_reason"):
            self.state.pop(key, None)
        self.state.update(status=status, updated_at=int(time.time()))
        if sample:
            self.state.update(target_ipv6=sample["target"], bound_ipv6=sample["bound"],
                              ipv6_public=sample["public"], ipv4_public=sample["ipv4"],
                              tls_probe=sample.get("tls_probe", {}),
                              address_mode=sample.get('address_mode', 'auto'),
                              default_source_ipv6=sample.get('default_source_ipv6', sample['target']),
                              stable_candidates=sample.get('stable_candidates', []))
        return {k: v for k, v in self.state.items() if k not in ("uid_hash",)}

    def reset_failures(self):
        self.state["failures"] = 0
        self.state.pop("last_failure_at", None)

    def allowed(self, sample, expected_bound=None):
        allowed = {"::", *sample["owned"]}
        if self.state.get("last_successful_ipv6"):
            allowed.add(self.state["last_successful_ipv6"])
        if expected_bound is not None:
            return sample["bound"] == expected_bound
        return sample["bound"] in allowed

    def step(self, now, allow_send=True, expected_bound=None):
        if not self.enabled:
            return self.result("Paused")
        if self.state.get("blocked"):
            # Resolve uncertainty through observation only; this branch never sends a request.
            observed = self.transport.sample()
            if not (observed["public"] and observed["ipv4"]):
                self.reset_failures()
                return self.result("ManualReviewRequired", observed)
            self.reset_failures()
            self.state.update(blocked=False, last_successful_ipv6=observed["target"])
            self.state.pop("request_outcome_unknown", None)
            status = "Online" if self.allowed(observed) else "OnlineSharedBinding"
            return self.result(status, observed)
        before = self.transport.sample()
        if before["public"]:
            self.reset_failures()
            self.state["last_successful_ipv6"] = before["target"]
            return self.result("Online" if self.allowed(before) else "OnlineSharedBinding", before)
        if not self.allowed(before, expected_bound):
            self.reset_failures()
            return self.result("OtherDeviceBound", before)
        if not before["ipv4"]:
            self.reset_failures()
            return self.result("IPv4Unavailable", before)
        if not allow_send:
            return self.result("ProbeOnlyNeedsAssociation", before)
        if (self.state.get("failure_target") != before["target"]
                or not 0 <= now - self.state.get("last_failure_at", 0) <= 180):
            self.reset_failures()
        self.state.update(failure_target=before["target"], last_failure_at=now,
                          failures=self.state.get("failures", 0) + 1)
        if expected_bound is None and self.state["failures"] < 3:
            return self.result("ConfirmingFailure", before)
        if now - self.state.get("last_attempt", 0) < 3600:
            return self.result("AssociationCooldown", before)
        url = self.transport.redirect(before)
        fresh = self.transport.sample()
        if fresh["public"]:
            self.reset_failures()
            self.state["last_successful_ipv6"] = fresh["target"]
            return self.result("Online" if self.allowed(fresh) else "OnlineSharedBinding", fresh)
        if (fresh["target"] != before["target"] or fresh["local4"] != before["local4"]
                or fresh["bound"] != before["bound"] or not fresh["ipv4"]
                or not self.allowed(fresh, expected_bound)):
            self.reset_failures()
            return self.result("CampusSessionChanged", fresh)
        # Reserve before sending: restarts must preserve both uncertainty and the hourly limit.
        self.state.update(blocked=True, last_attempt=now, previous_bound_ipv6=fresh["bound"],
                          associations=self.state.get("associations", 0) + 1)
        self.save(self.state)
        try:
            self.transport.link(url, fresh["target"], fresh["target"], fresh["bound"])
        except GuardPause:
            self.state["blocked"] = False
            return self.result("CampusSessionChanged", fresh)
        except Exception:
            self.state["request_outcome_unknown"] = True
        self.settle(1)
        after = self.transport.sample()
        if after["public"] and after["ipv4"]:
            self.reset_failures()
            self.state.update(blocked=False, last_successful_ipv6=after["target"])
            self.state.pop("request_outcome_unknown", None)
            return self.result("Associated" if after["bound"] == fresh["target"] else "OnlineSharedBinding", after)
        # Restore only the observed previous binding, and only while our own new binding remains.
        previous = fresh["bound"]
        if after["ipv4"] and after["bound"] == fresh["target"] and previous != "::":
            restore = retarget(url, fresh["target"], previous)
            self.state["restores"] = self.state.get("restores", 0) + 1
            self.save(self.state)
            try:
                self.transport.link(restore, previous, fresh["target"], fresh["target"])
            except Exception:
                pass
        return self.result("ManualReviewRequired", after)


def describe(state):
    status = state.get("status", "NotChecked")
    if status != "Paused" and state.get("wifi_only"):
        message = {
            "NoGlobalIPv6": "当前 Wi-Fi 尚未分配公网 IPv6 地址",
            "NoIPv6Route": "当前 Wi-Fi 尚未获得 IPv6 出站路由",
            "NoWiFiSource": "当前默认 IPv6 出站地址不属于 Wi-Fi",
            "PublicProbeFailed": "当前 Wi-Fi 已取得 IPv6，公网检测未通过",
            "ObservationUnavailable": "本轮无法读取 Wi-Fi IPv6 状态",
        }.get(state.get("wifi_ipv6_reason"), "当前 Wi-Fi 的 IPv6 外网正常")
        print(message)
        print("当前 Wi-Fi 仅检测连通性，校园认证暂缓。")
    else:
        print(TEXT.get(status, status))
    for key, label in (("updated_at", "最近检查"), ("target_ipv6", "本机出站 IPv6"),
                       ("bound_ipv6", "校园当前关联"), ("associations", "关联尝试次数")):
        if state.get(key) is not None:
            value = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(state[key])) if key == "updated_at" else state[key]
            print(label + "：" + str(value))


def execute(home, mode, expected_bound=None):
    home = Path(home)
    if not home.is_dir():
        raise ValueError("本机 IPv6 维护尚未配置：缺少运行目录。")
    with (home / "cycle.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"status": "CycleBusy"}
        policy = read_policy(home / "policy.json", require_enrollment=mode != "pause")
        if mode in ("pause", "resume"):
            policy["enabled"] = mode == "resume"
            atomic_json(home / "policy.json", policy)
            return {"status": "Paused" if mode == "pause" else "Resumed"}
        state = read_json(home / "state.json", {})
        send = mode in ("cycle", "associate-once")
        if mode == "probe":
            state = copy.deepcopy(state)
            state.pop("blocked", None)
        transport = Transport(policy, send)
        controller = Controller(transport, state,
                                lambda value: atomic_json(home / "state.json", value),
                                policy.get("enabled") is True)
        try:
            result = controller.step(int(time.time()), send, expected_bound)
        except GuardPause as exc:
            controller.reset_failures()
            result = controller.result(str(exc))
            if (mode != "associate-once" and policy.get("address_mode", "auto") == "auto"
                    and str(exc) in ("NetworkChanged", "AccountChanged")):
                try:
                    sample, reason = transport.observe_wifi()
                except (OSError, subprocess.SubprocessError):
                    sample = {"target": None, "bound": None, "public": False, "ipv4": None}
                    reason = "ObservationUnavailable"
                result = controller.result("Online" if sample["public"] else str(exc), sample)
                result.update(wifi_only=True, wifi_ipv6_reason=reason)
            if exc.reason:
                result["guard_reason"] = exc.reason
                result["guard_context"] = exc.details
        except Exception as exc:
            controller.reset_failures()
            result = controller.result("ManualReviewRequired" if state.get("blocked") else "ProbeUnknown")
            result["error_class"] = type(exc).__name__
        atomic_json(home / ("state.json" if send else "last-probe.json"), result)
        return result


def menu(home):
    while True:
        print("\n校园 IPv6 自动维护\n1 查看状态  2 只读检测  3 暂停  4 恢复维护  5 查看日志  0 退出")
        choice = input("请选择：").strip()
        if choice == "0":
            return
        if choice == "1":
            describe(current_status(home))
        elif choice in ("2", "3", "4"):
            describe(execute(home, {"2": "probe", "3": "pause", "4": "resume"}[choice]))
        elif choice == "5":
            log = home / "events.log"
            print("\n".join(log.read_text().splitlines()[-12:]) if log.exists() else "暂无日志")


def current_status(home):
    state = read_json(home / "state.json", {})
    if read_policy(home / "policy.json", require_enrollment=False).get("enabled") is not True:
        state["status"] = "Paused"
    return state


def network_service(interface):
    output = subprocess.check_output(['/usr/sbin/networksetup', '-listnetworkserviceorder'], text=True, timeout=5)
    current = None
    matches = []
    for line in output.splitlines():
        match = re.fullmatch(r'\(\d+\) (.+)', line.strip())
        if match:
            current = match.group(1)
        if current and re.search(r'Device:\s*' + re.escape(interface) + r'\)', line):
            matches.append(current)
    if len(matches) != 1 or any(ord(c) < 32 for c in matches[0]) or len(matches[0]) > 120:
        raise ValueError('无法唯一确认网络服务')
    return matches[0]


def ipv6_configuration(service):
    output = subprocess.check_output(['/usr/sbin/networksetup', '-getinfo', service], text=True, timeout=5)
    def field(name):
        match = re.search(r'^' + re.escape(name) + r':\s*(.*)$', output, re.M)
        return match.group(1).strip() if match else None
    mode = field('IPv6')
    address = field('IPv6 IP address')
    try:
        address = ipv6(address.split('%', 1)[0])
    except (ValueError, AttributeError):
        pass
    return {'mode': 'Manual' if mode in ('Manual', 'Manually') else mode,
            'address': address, 'router': field('IPv6 Router')}


def network_options(home):
    policy = read_policy(Path(home) / 'policy.json')
    transport = Transport(policy, False)
    context = transport.context(enforce_fixed=False)
    service = network_service(policy['interface'])
    config = ipv6_configuration(service)
    route = subprocess.check_output(['/sbin/route', '-n', 'get', '-inet6', 'default'], text=True, timeout=4)
    gateway = re.search(r'gateway:\s*(\S+)', route)
    if not gateway or not re.search(r'interface:\s*' + re.escape(policy['interface']) + r'\s', route):
        raise ValueError('当前 IPv6 网关不经过目标接口')
    gateway = str(ipaddress.IPv6Address(gateway.group(1).split('%', 1)[0]))
    if not ipaddress.IPv6Address(gateway).is_link_local:
        raise ValueError('IPv6 网关不符合已验证的校园配置')
    location = subprocess.check_output(['/usr/sbin/networksetup', '-getcurrentlocation'], text=True, timeout=5).strip()
    return {'interface': policy['interface'], 'service': service, 'location': location,
            'mode': policy.get('address_mode', 'auto'), 'fixedIpv6': policy.get('fixed_ipv6'),
            'candidates': context['stable_candidates'], 'defaultIpv6': context['target'],
            'prefixLength': ipaddress.IPv6Network(policy['prefix']).prefixlen,
            'gateway': gateway, 'systemIpv6': config}


def set_address_policy(home, mode, address=None):
    home = Path(home)
    with (home / 'cycle.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        policy = read_policy(home / 'policy.json', require_enrollment=mode == 'fixed')
        if mode not in ('auto', 'fixed'):
            raise ValueError('无效的本机地址设置')
        if mode == 'fixed':
            context = Transport(policy, False).context(enforce_fixed=False)
            address = ipv6(address)
            if address not in context['stable_candidates'] or context['target'] != address:
                raise ValueError('固定地址尚未成为本机默认出站地址')
            policy['fixed_ipv6'] = address
        else:
            policy.pop('fixed_ipv6', None)
        policy['address_mode'] = mode
        atomic_json(home / 'policy.json', policy)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, default=HOME)
    parser.add_argument("mode", choices=("cycle", "probe", "status", "pause", "resume", "menu", "associate-once", "address-info"))
    parser.add_argument("--expected-bound")
    args = parser.parse_args()
    if args.mode == "associate-once" and args.expected_bound is None:
        parser.error("associate-once requires the explicitly approved current binding")
    if args.expected_bound is not None:
        args.expected_bound = ipv6(args.expected_bound)
    if args.mode == "menu":
        menu(args.home)
        return
    if args.mode == "status":
        describe(current_status(args.home))
        return
    if args.mode == 'address-info':
        print(json.dumps(network_options(args.home), ensure_ascii=False))
        return
    result = execute(args.home, args.mode, args.expected_bound)
    if args.mode in ("cycle", "associate-once"):
        handler = RotatingFileHandler(args.home / "events.log", maxBytes=262144, backupCount=1)
        logger = logging.getLogger("mv6")
        logger.setLevel(logging.INFO)
        logger.addHandler(handler)
        logger.info(json.dumps(result, ensure_ascii=False))
        handler.close()
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (OSError, ValueError, RuntimeError) as exc:
        print("本机 IPv6 维护操作未完成：" + str(exc), file=sys.stderr)
        raise SystemExit(1)

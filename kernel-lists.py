#!/usr/bin/env python3
"""The new drivers and the firmware files of the kernel that FOS builds (fos#398).

FOS builds each driver into the kernel and has no firmware package. So a new
driver is off until somebody switches it on, and a firmware file that is not in
CONFIG_EXTRA_FIRMWARE is missing. This script makes two lists from the kernel
source, and checks that each line has an answer.

  kernel-lists.py make <old source> <new source>
      Writes configs/kernel-lists/new-options.tsv and firmware.tsv. <old source>
      is the last kernel of the line that FOS had before (6.18.65 for 7.3.x),
      also for a point release: the answers then stay valid. <new source> is the
      unpacked KERNEL_VERSION. Needs make and gcc, and some seconds.

  kernel-lists.py check
      Needs no kernel source. Fails when
      - a list or a config was not made for KERNEL_VERSION of build.sh,
      - a config has other options than when the firmware list was made,
      - a new option is off in a kernel, and configs/kernel-lists/off.txt has no
        reason,
      - a driver asks for a file that is not in CONFIG_EXTRA_FIRMWARE, and
        configs/kernel-lists/no-firmware.txt has no reason,
      - a reason matches nothing any more.
"""
import fnmatch
import hashlib
import os
import re
import subprocess
import sys

HERE = os.environ.get('FOS_ROOT') or os.path.dirname(os.path.abspath(__file__))
CONFIGS = os.path.join(HERE, 'configs')
LISTS = os.path.join(CONFIGS, 'kernel-lists')
# FOS name of the architecture -> the name in arch/ of the kernel
ARCHES = {'x64': 'x86', 'x86': 'x86', 'arm64': 'arm64'}

# What decides if FOS starts on a computer, and finds its network and its disks.
GROUPS = '''
arch/x86 arch/arm64
drivers/acpi drivers/ata drivers/base drivers/block drivers/bus drivers/cpufreq
drivers/cpuidle drivers/firmware drivers/hv drivers/idle drivers/iommu
drivers/irqchip drivers/md drivers/memstick drivers/message drivers/mfd
drivers/misc drivers/mmc drivers/mtd drivers/net drivers/nvdimm drivers/nvme
drivers/pci drivers/platform drivers/scsi drivers/soc drivers/thunderbolt
drivers/ufs drivers/usb drivers/virtio
'''.split()
# Not a card that images a computer: Wi-Fi, vehicle buses, switch chips, modems.
NOT = '''
arch/x86/kvm arch/arm64/kvm drivers/net/can drivers/net/dsa drivers/net/ieee802154
drivers/net/wireless drivers/net/wwan drivers/usb/gadget
'''.split()


def in_groups(path):
    def under(tops):
        return any(path == t or path.startswith(t + '/') for t in tops)
    return under(GROUPS) and not under(NOT)


def kernel_version():
    text = open(os.path.join(HERE, 'build.sh')).read()
    return re.search(r"KERNEL_VERSION='([^']+)'", text)[1]


def config_path(arch):
    return os.path.join(CONFIGS, f'kernel{arch}.config')


def read_config(arch):
    """Each option that the kernel offers, with 'n' for one that is off."""
    values = {}
    for line in open(config_path(arch)):
        m = re.match(r'CONFIG_(\w+)=(.*)', line)
        if m:
            values[m[1]] = m[2]
        m = re.match(r'# CONFIG_(\w+) is not set', line)
        if m:
            values[m[1]] = 'n'
    return values


def config_sum(arch):
    """Changes with each option except the firmware list and the build tools."""
    lines = sorted(f'{k}={v}' for k, v in read_config(arch).items()
                   if v != 'n' and not re.match(r'EXTRA_FIRMWARE|(CC|GCC|AS|LD|LLD|CLANG|RUSTC|PAHOLE|BINDGEN)_', k))
    return hashlib.sha256('\n'.join(lines).encode()).hexdigest()[:16]


# ---- make ----------------------------------------------------------------

def kconfig_options(root):
    """Each option with a prompt: name -> (Kconfig file, prompt, depends on)."""
    found = {}
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            if not name.startswith('Kconfig'):
                continue
            path = os.path.relpath(os.path.join(base, name), root)
            text = open(os.path.join(root, path), errors='replace').read().replace('\\\n', ' ')
            current = None
            for line in text.splitlines():
                m = re.match(r'\s*(?:menu)?config\s+(\w+)\s*$', line)
                if m:
                    current = found.setdefault(m[1], {'path': path, 'type': '', 'prompt': '', 'depends': []})
                    continue
                if re.match(r'(choice|endchoice|menu|endmenu|if|endif|source|comment)\b', line):
                    current = None
                if current is None:
                    continue
                m = re.match(r'\s+(?:def_)?(bool|tristate|string|int|hex)\b\s*(?:"((?:[^"\\]|\\.)*)")?', line)
                if m and not current['type']:
                    current['type'], current['prompt'] = m[1], m[2] or ''
                m = re.match(r'\s+prompt\s+"((?:[^"\\]|\\.)*)"', line)
                if m:
                    current['prompt'] = m[1]
                m = re.match(r'\s+depends on (.*)', line)
                if m:
                    current['depends'].append(' '.join(m[1].split()))
    return found


# Kbuild itself says which files a config builds: this reads a directory's
# Makefile with the config and prints its objects.
PROBE = r'''
include %(config)s
srctree := .
srcroot := .
objtree := .
src := $(obj)
ARCH := %(arch)s
SRCARCH := %(arch)s
include scripts/Kbuild.include
obj-y :=
obj-m :=
lib-y :=
include $(or $(wildcard $(obj)/Kbuild),$(obj)/Makefile)
$(foreach o,$(obj-y) $(lib-y),$(info OBJ $(o) $($(o:.o=-objs)) $($(o:.o=-y))))
.PHONY: none
none: ;@:
'''


def built_sources(root, arch):
    probe = PROBE % {'config': config_path(arch), 'arch': ARCHES[arch]}
    built, seen, todo = set(), set(), [g for g in GROUPS if g != 'arch/x86' and g != 'arch/arm64']
    todo.append(f'arch/{ARCHES[arch]}')
    while todo:
        path = os.path.normpath(todo.pop())
        if path in seen:
            continue
        seen.add(path)
        if not any(os.path.exists(os.path.join(root, path, n)) for n in ('Kbuild', 'Makefile')):
            continue
        r = subprocess.run(['make', '-rR', '-s', '-f', '-', f'obj={path}', 'none'],
                           cwd=root, input=probe, text=True, capture_output=True)
        if r.returncode:
            sys.exit(f'Could not read the Makefile of {path}: {r.stderr.strip()}')
        for line in r.stdout.splitlines():
            if not line.startswith('OBJ '):
                continue
            for obj in line.split()[1:]:
                full = os.path.normpath(os.path.join(path, obj))
                if obj.endswith('/'):
                    todo.append(full)
                elif obj.endswith('.o'):
                    built.add(full[:-2] + '.c')
    return {c for c in built if in_groups(c) and os.path.exists(os.path.join(root, c))}


INCLUDE = re.compile(r'^[ \t]*#[ \t]*include[ \t]*[<"]([^>"]+)[>"].*$', re.M)


def defines(root, path, done):
    """The #define lines of a header and of the headers that it includes."""
    if path in done or len(done) > 400:
        return ''
    done.add(path)
    text = open(os.path.join(root, path), errors='replace').read().replace('\\\n', ' ')
    out = [header_defines(root, path, n, done) for n in INCLUDE.findall(text)]
    out += [line + '\n' for line in text.splitlines()
            if re.match(r'\s*#\s*define\s', line)
            and not re.match(r'\s*#\s*define\s+(MODULE_FIRMWARE|IS_\w+|__stringify\w*|CONFIG_)', line)]
    return ''.join(out)


def header_defines(root, source, name, done):
    # The version of a file name is in a header of the driver, also in include/
    near = os.path.normpath(os.path.join(os.path.dirname(source), name))
    driver = re.sub(r'\W', '', os.path.basename(os.path.dirname(source)))
    shared = os.path.join('include', name)
    if os.path.exists(os.path.join(root, near)):
        return defines(root, near, done)
    if os.path.exists(os.path.join(root, shared)) and (driver in name or 'fw' in name):
        return defines(root, shared, done)
    return ''


def firmware_of(root, source, config):
    text = open(os.path.join(root, source), errors='replace').read()
    if 'MODULE_FIRMWARE' not in text:
        # It asks for a file, and does not say which one
        return {'?'} if re.search(r'\brequest_(partial_)?firmware\w*\s*\(|\bfirmware_request_\w+\s*\(', text) else set()
    done = {source}
    body = INCLUDE.sub(lambda m: header_defines(root, source, m[1], done), text)
    head = ''.join(f'#define CONFIG_{k} 1\n' for k, v in config.items() if v == 'y')
    head += ('#define __stringify_1(x...) #x\n#define __stringify(x...) __stringify_1(x)\n'
             '#define MODULE_FIRMWARE(x) @FW@ x @END@\n'
             '#define IS_ENABLED(x) x\n#define IS_BUILTIN(x) x\n#define IS_REACHABLE(x) x\n')
    r = subprocess.run(['gcc', '-E', '-P', '-w', '-undef', '-'], input=head + body, text=True, capture_output=True)
    names = set()
    for part in re.findall(r'@\s*FW\s*@(.*?)@\s*END\s*@', r.stdout, re.S):
        if re.sub(r'"(?:[^"\\]|\\.)*"', '', part).strip():
            names.add('?')
        else:
            names.add(''.join(re.findall(r'"((?:[^"\\]|\\.)*)"', part)))
    return names or {'?'}


def source_version(root):
    text = open(os.path.join(root, 'Makefile')).read()
    return '.'.join(re.search(rf'^{k} = (\d+)$', text, re.M)[1] for k in ('VERSION', 'PATCHLEVEL', 'SUBLEVEL'))


def make(old, new):
    version = kernel_version()
    if source_version(new) != version:
        sys.exit(f'{new} is Linux {source_version(new)}, and build.sh has {version}')
    os.makedirs(LISTS, exist_ok=True)
    before, after = kconfig_options(old), kconfig_options(new)
    with open(os.path.join(LISTS, 'new-options.tsv'), 'w') as out:
        out.write(f'# Made by kernel-lists.py. Do not edit.\n# kernel {version}\n# compared with {source_version(old)}\n')
        for name, o in sorted(after.items(), key=lambda i: (i[1]['path'], i[0])):
            if name not in before and o['prompt'] and o['type'] in ('bool', 'tristate') and in_groups(o['path']):
                out.write('\t'.join((name, o['path'], o['prompt'], ' && '.join(o['depends']))).rstrip() + '\n')
    rows = {}
    for arch in ARCHES:
        config = read_config(arch)
        for source in built_sources(new, arch):
            for name in firmware_of(new, source, config):
                rows.setdefault((source, name), []).append(arch)
    with open(os.path.join(LISTS, 'firmware.tsv'), 'w') as out:
        out.write(f'# Made by kernel-lists.py. Do not edit.\n# kernel {version}\n')
        for arch in ARCHES:
            out.write(f'# config {arch} {config_sum(arch)}\n')
        for (source, name), arches in sorted(rows.items()):
            out.write(f'{source}\t{name}\t{",".join(arches)}\n')


# ---- check ---------------------------------------------------------------

def read_list(name):
    head, rows = {}, []
    path = os.path.join(LISTS, name)
    for line in open(path) if os.path.exists(path) else ():
        line = line.rstrip('\n')
        m = re.match(r'# (kernel|config \w+) (\S+)$', line)
        if m:
            head[m[1]] = m[2]
        elif line and not line.startswith('#'):
            rows.append(line.split('\t'))
    return head, rows


class Reasons:
    """Lines of `<pattern> [<arch>,...:] <reason>`; * in a pattern matches all."""

    def __init__(self, name, fail):
        self.name, self.rows, self.used = name, [], set()
        for n, line in enumerate(open(os.path.join(LISTS, name)), 1):
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            pattern, _, reason = line.partition(' ')
            m = re.match(r'\[([\w,]+)\]\s*(.*)', reason.strip())
            arches, reason = (m[1].split(','), m[2]) if m else (list(ARCHES), reason.strip())
            if not reason:
                fail(f'{name}:{n}: {pattern} has no reason')
            self.rows.append((n, pattern, arches))

    def has(self, arch, *names):
        hits = [r for r in self.rows if arch in r[2] and any(fnmatch.fnmatchcase(x, r[1]) for x in names)]
        self.used.update(r[0] for r in hits)
        return bool(hits)

    def unused(self):
        return [r for r in self.rows if r[0] not in self.used]


def check():
    problems = []
    fail = problems.append
    version = kernel_version()
    again = 'Run: ./kernel-lists.py make <old source> <new source>'
    configs = {a: read_config(a) for a in ARCHES}
    options, firmware = read_list('new-options.tsv'), read_list('firmware.tsv')
    for name, (head, rows) in (('new-options.tsv', options), ('firmware.tsv', firmware)):
        if head.get('kernel') != version:
            fail(f'{name} is for Linux {head.get("kernel")}, and build.sh has {version}. {again}')
    for arch in ARCHES:
        m = re.search(r'^# Linux/\S+ (\S+) Kernel Configuration', open(config_path(arch)).read(), re.M)
        if not m or m[1] != version:
            fail(f'kernel{arch}.config is for Linux {m and m[1]}, and build.sh has {version}. Run make oldconfig')
        if firmware[0].get(f'config {arch}') != config_sum(arch):
            fail(f'kernel{arch}.config changed after firmware.tsv was made. {again}')
    if not firmware[1]:
        fail('firmware.tsv is empty')

    off = Reasons('off.txt', fail)
    for name, path, *rest in options[1]:
        states = {a: configs[a].get(name) for a in ARCHES}
        if 'y' in states.values():
            # Where the kernel does not offer it, there is nothing to switch on
            open_in = [a for a in ARCHES if states[a] == 'n']
        else:
            open_in = list(ARCHES)
        missing = [a for a in open_in if not off.has(a, name, f'{path}:{name}')]
        if missing:
            offered = 'off' if 'n' in states.values() else 'hidden, depends on ' + (rest[1] if len(rest) > 1 else '?')
            fail(f'new option {name} ({rest[0]}, {path}) is {offered} in {",".join(missing)}: switch it on, or give the reason in off.txt')

    absent = Reasons('no-firmware.txt', fail)
    built_in = {a: configs[a].get('EXTRA_FIRMWARE', '').strip('"').split() for a in ARCHES}
    for source, name, arches in firmware[1]:
        missing = [a for a in arches.split(',') if name not in built_in[a] and not absent.has(a, source, name)]
        if missing:
            what = 'a file that it does not name' if name == '?' else name
            fail(f'{source} asks for {what} in {",".join(missing)}: add it to CONFIG_EXTRA_FIRMWARE, or give the reason in no-firmware.txt')
    if not problems:
        for reasons in (off, absent):
            for n, pattern, _ in reasons.unused():
                fail(f'{reasons.name}:{n}: {pattern} matches nothing that needs a reason. Remove the line')
    for p in problems:
        print('FAIL', p)
    if not problems:
        print(f'ok   {len(options[1])} new options and {len(firmware[1])} firmware files of Linux {version} have an answer')
    return 1 if problems else 0


if __name__ == '__main__':
    if len(sys.argv) == 4 and sys.argv[1] == 'make':
        make(os.path.abspath(sys.argv[2]), os.path.abspath(sys.argv[3]))
    elif sys.argv[1:] != ['check']:
        sys.exit(__doc__)
    sys.exit(check())

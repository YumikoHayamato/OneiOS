#!/usr/bin/env python3
"""OneiOS's no-loss guard: checks what is about to be staged or booted against docs/baseline.json.

  python3 -I tools/baseline-check.py [what to check ...] [--require COMPONENT,...] [--waive ID=REASON ...]

What to check (give what you have; each one turns its part of the baseline on):
  --image IMG            a crosvm Image of xnuloader-crosvm (IMG.adt beside it is read when it is there): its boot
                         arguments against take25's, its device tree, the kernel inside it, the addon inside it (entries,
                         the plug-in's and Turnip's strings), the addon's CDHashes in its trust caches. May be repeated.
  --set DIR              an image set (DIR or DIR/24A446): its kernel.kc, its kernel.kc.gpuaddon when it has one and its
                         overlay/userland/owner-trust.json, as --kernel, --addon and --trust (which win when given too)
  --kernel KC            a kernel.kc (KC.build.json beside it gives the tree it was built from)
  --addon FILE           a boot addon (NGPUADD2): entries, the plug-in, Turnip
  --trust JSON           the owner-trust.json that goes with --addon: every Mach-O of the addon must be in it
  --plugin FILE          a NativeAdrenoMetal Mach-O by itself; --turnip FILE its libvulkan_freedreno.dylib
  --tool FILE            the oneios-tool that runs vm-boot
  --vmboot-args "..."    the options given to `oneios-tool phone vm-boot` (--pin, --pin-first 2, ...); the files named
                         by --bridgectl, --virgl, --wifictl and --bridge are read when they are on this machine
  --loader FILE          the xnuloader-crosvm binary
  --series FILE          a kernel patch series (kernel/patches/oneios-hosted/series)
  --tree DIR             a work tree a build is about to be made from: its ancestry, sources and series
Other options:
  --profile parity|take25  parity (the default) = take25 + the gains proven since: what a build must pass. take25 = the
                         items of the last validated build only (the baseline's "gain" items are left out): take25's own
                         files pass it; it is for tests and for telling an old loss from a missing gain
  --require A,B,...      components that must be checked: one that could not be (no input) fails the run
  --waive ID=REASON      accept one missing item, with its reason (repeatable; ID may be a glob inside one component,
                         e.g. 'kernel.gpu-*'); --waivers FILE the same, one `ID = reason` a line; the environment's
                         ONEIOS_BASELINE_WAIVE ('ID=reason;ID=reason') and ONEIOS_BASELINE_WAIVERS (a file) too
  --expect-missing IDS   for tests: pass exactly when the missing items are these (comma separated; '' for none)
  --list                 print the baseline's items and leave
  --json FILE            the result as JSON too
  -v                     name the items that pass too
Exit status: 0 nothing missing (or every missing item waived), 1 something missing, 2 a wrong call or an unreadable input.
Python because the task that made it asked so; it reads files only and needs no module outside the standard library
(the CDHash of a Mach-O comes from userland/roottweak/macho.py of this tree).
"""
import argparse
import fnmatch
import glob
import hashlib
import json
import mmap
import os
import re
import shlex
import struct
import subprocess
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
BASELINE = os.path.join(REPO, 'docs', 'baseline.json')
ADDON_MAGIC = b'NGPUADD2'
PLUGIN_ENTRY = 'addons/NativeAdrenoMetal.bundle/NativeAdrenoMetal'
TURNIP_ENTRY = 'addons/NativeAdrenoMetal.bundle/libvulkan_freedreno.dylib'


class Unchecked(Exception):
    """The item could not be checked (its input is not there)."""


def die(text):
    print('baseline: ' + text, file=sys.stderr)
    sys.exit(2)


def load(path):
    """The file's bytes, mapped (Images are 150 MiB)."""
    try:
        with open(path, 'rb') as f:
            if os.fstat(f.fileno()).st_size == 0:
                return b''
            return mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    except OSError as e:
        die(f'{path}: {e}')


def sha256(buf):
    return hashlib.sha256(buf).hexdigest()


# --- the boot addon (userland/apps/appsaddon.py's format) ---------------------------------------------------------------

def read_addon(blob):
    """[(name, mode, data)] of an NGPUADD2 addon; ValueError when it is not one."""
    if len(blob) < 24 or bytes(blob[:8]) != ADDON_MAGIC:
        raise ValueError('not an NGPUADD2 addon')
    count, _, total = struct.unpack_from('<IIQ', blob, 8)
    if total != len(blob) or not 0 < count <= 4096:
        raise ValueError(f'header: {count} entries, size {total} for {len(blob)} bytes')
    at, out = 24, []
    for _ in range(count):
        if len(blob) - at < 24:
            raise ValueError('entry header out of range')
        name_bytes, mode, size, packed = struct.unpack_from('<IIQQ', blob, at)
        at += 24
        if not 2 <= name_bytes <= 160 or len(blob) - at < ((name_bytes + 7) & ~7):
            raise ValueError('name out of range')
        name = bytes(blob[at:at + name_bytes - 1]).decode('utf-8', 'replace')
        at += (name_bytes + 7) & ~7
        if not packed or len(blob) - at < ((packed + 7) & ~7):
            raise ValueError(f'{name}: data out of range')
        data = zlib.decompress(bytes(blob[at:at + packed]))
        if len(data) != size:
            raise ValueError(f'{name}: {len(data)} bytes inflated, {size} declared')
        out.append((name, mode, data))
        at += (packed + 7) & ~7
    if at != len(blob):
        raise ValueError('bytes after the last entry')
    return out


def addon_in_image(img):
    """(offset, entries) of the addon an Image carries, or (None, None). The kernel has the magic too: each hit is tried."""
    at = 0
    while True:
        hit = img.find(ADDON_MAGIC, at)
        if hit < 0:
            return None, None
        at = hit + 1
        if len(img) - hit < 24:
            continue
        count, _, total = struct.unpack_from('<IIQ', img, hit + 8)
        if not 0 < count <= 4096 or not 24 < total <= (64 << 20) or hit + total > len(img):
            continue
        try:
            return hit, read_addon(img[hit:hit + total])
        except (ValueError, zlib.error):
            continue


def macho_module():
    for root in (REPO, os.environ.get('ONEIOS_REPO', '')):
        if root and os.path.isfile(os.path.join(root, 'userland', 'roottweak', 'macho.py')):
            sys.path.insert(0, os.path.join(root, 'userland'))
            try:
                from roottweak import macho
                return macho
            except Exception:
                sys.path.pop(0)
    return None


def addon_cdhashes(entries, macho):
    """[(entry name, cdhash, arch)] of every Mach-O slice in the addon."""
    out = []
    for name, _, data in entries:
        if not macho.is_macho(data[:8]):
            continue
        try:
            for s in macho.describe(data):
                out.append((name, s['cdhash'], s['arch']))
        except macho.MachOError as e:
            out.append((name, None, str(e)))
    return out


# --- the Image: boot arguments and device tree ----------------------------------------------------------------------

ARG_ANCHORS = (b'debug=0x', b'sheng-smp=', b'oneios-frame-seq=')


def command_lines(img):
    """[(start, end, text)] of the printable runs in the Image that look like a kernel command line."""
    seen, out = set(), []
    for anchor in ARG_ANCHORS:
        at = 0
        while True:
            hit = img.find(anchor, at)
            if hit < 0:
                break
            at = hit + 1
            start = hit
            while start > 0 and 0x20 <= img[start - 1] <= 0x7e and hit - start < 4096:
                start -= 1
            end = hit
            while end < len(img) and 0x20 <= img[end] <= 0x7e and end - hit < 4096:
                end += 1
            if start in seen:
                continue
            seen.add(start)
            text = bytes(img[start:end]).decode('ascii')
            if sum('=' in t for t in text.split()) >= 5 and '%' not in text:
                out.append((start, end, text))
    return out


def boot_args(lines):
    """The Image's boot arguments: the longest command line found."""
    return max((t for _, _, t in lines), key=len) if lines else None


def parse_adt(buf):
    """{node path: {property: value}} of an Apple device tree; ValueError when it is not one."""
    nodes = {}

    def node(off, parent):
        if off + 8 > len(buf):
            raise ValueError('node out of range')
        nprops, nkids = struct.unpack_from('<II', buf, off)
        off += 8
        if nprops > 4096 or nkids > 4096:
            raise ValueError('not a device tree')
        props = {}
        for _ in range(nprops):
            if off + 36 > len(buf):
                raise ValueError('property out of range')
            name = bytes(buf[off:off + 32]).split(b'\0')[0].decode('latin1')
            length = struct.unpack_from('<I', buf, off + 32)[0] & 0x7fffffff
            props[name] = bytes(buf[off + 36:off + 36 + length])
            off += 36 + ((length + 3) & ~3)
        name = props.get('name', b'').split(b'\0')[0].decode('latin1')
        path = '/' if parent is None else (parent.rstrip('/') + '/' + name)
        nodes[path] = props
        for _ in range(nkids):
            off = node(off, path)
        return off

    end = node(0, None)
    if end != len(buf):
        raise ValueError(f'{len(buf) - end} bytes after the tree')
    return nodes


def adt_record(img, name):
    """The value of the first property NAME found as a raw record in the Image (no sidecar tree), or None."""
    key = name.encode().ljust(32, b'\0')
    hit = img.find(key)
    if hit < 0 or hit + 36 > len(img):
        return None
    length = struct.unpack_from('<I', img, hit + 32)[0] & 0x7fffffff
    if length > 1 << 20:
        return None
    return bytes(img[hit + 36:hit + 36 + length])


def text_of(value):
    return value.split(b'\0')[0].decode('latin1')


# --- what is being checked ----------------------------------------------------------------------------------------

class Subject:
    """One thing under check with what could be read of it: an Image, or the loose files given on the command line."""

    def __init__(self, label):
        self.label = label
        self.have = {}          # input name -> value
        self.notes = []         # lines for the report's head
        self.why_not = {}       # input name -> why it is not there

    def get(self, name):
        if name not in self.have:
            raise Unchecked(self.why_not.get(name, f'no {name} given'))
        return self.have[name]


def find_outside(buf, needle, spans):
    at = 0
    while True:
        hit = buf.find(needle, at)
        if hit < 0:
            return -1
        if not any(s <= hit < e for s, e in spans):
            return hit
        at = hit + 1


def take_addon(subject, entries, where):
    subject.have['addon'] = entries
    by_name = {n: d for n, _, d in entries}
    for key, entry in (('plugin', PLUGIN_ENTRY), ('turnip', TURNIP_ENTRY)):
        if entry in by_name:
            subject.have[key] = (by_name[entry], [])
            subject.notes.append(f'  {key:7} {entry.rsplit("/", 1)[1]} of {where}: {len(by_name[entry])} bytes, sha256 {sha256(by_name[entry])[:16]}')
        else:
            subject.why_not[key] = f'{where} has no {entry}'


def subject_of_image(path, adt_path=None):
    s = Subject(path)
    img = load(path)
    s.have['image'] = img
    s.notes.append(f'  image   {path}: {len(img)} bytes, sha256 {sha256(img)[:16]}')
    lines = command_lines(img)
    s.have['cmdlines'] = lines
    args = boot_args(lines)
    if args is None:
        s.why_not['bootargs'] = 'no kernel command line found in the Image'
    else:
        s.have['bootargs'] = args
        s.notes.append(f'  args    {len(args)} bytes')
    s.have['kernel'] = (img, [(a, b) for a, b, _ in lines])
    adt_path = adt_path or path + '.adt'
    if os.path.isfile(adt_path):
        try:
            s.have['adt'] = parse_adt(load(adt_path))
            s.notes.append(f'  tree    {adt_path}')
        except (ValueError, struct.error) as e:
            s.why_not['adt'] = f'{adt_path}: {e}'
    else:
        s.have['adt_raw'] = img
        s.notes.append('  tree    read from the Image itself (no .adt beside it)')
    at, entries = addon_in_image(img)
    if entries is None:
        s.why_not['addon'] = 'the Image carries no boot addon'
        s.why_not['plugin'] = s.why_not['turnip'] = 'the Image carries no boot addon'
    else:
        s.have['addon_at'] = at
        s.notes.append(f'  addon   inside the Image at 0x{at:x}: {len(entries)} entries')
        take_addon(s, entries, 'the Image\'s addon')
    return s


# --- the checks ---------------------------------------------------------------------------------------------------

def arg_value(args, name):
    """The value of NAME=... in the arguments, True for a bare word, None when absent (the last one wins, as in XNU)."""
    found = None
    for token in args.split():
        if token == name:
            found = True
        elif token.startswith(name + '='):
            found = token[len(name) + 1:]
    return found


def check_bootargs_tokens(s, c):
    tokens = s.get('bootargs').split()
    missing = [t for t in c['all'] if t not in tokens]
    return (not missing, 'missing: ' + ' '.join(missing) if missing else f'{len(c["all"])} arguments')


def check_bootarg(s, c):
    value = arg_value(s.get('bootargs'), c['name'])
    if value is None:
        return False, f'{c["name"]} is not in the boot arguments'
    if 'value' in c:
        return value == c['value'], f'{c["name"]}={value}' + ('' if value == c['value'] else f' (take25: {c["value"]})')
    if 'min' in c:
        try:
            ok = int(str(value), 0) >= c['min']
        except ValueError:
            ok = False
        return ok, f'{c["name"]}={value}' + ('' if ok else f' (at least {c["min"]})')
    if 'members' in c:
        have = [] if value is True else value.split(',')
        missing = [m for m in c['members'] if m not in have]
        extra = [m for m in have if m not in c['members']]
        text = f'{c["name"]}: ' + ('missing ' + ','.join(missing) if missing else f'{len(c["members"])} of take25\'s')
        return not missing, text + (f'; more than take25: {",".join(extra)}' if extra else '')
    raise ValueError('bootarg check without value, min or members')


def check_bootargs_max_bytes(s, c):
    n = len(s.get('bootargs'))
    return n <= c['max'], f'{n} bytes (at most {c["max"]})'


def adt_value(s, node, prop):
    if 'adt' in s.have:
        return s.have['adt'].get(node, {}).get(prop)
    if 'adt_raw' in s.have:
        return adt_record(s.have['adt_raw'], prop)
    raise Unchecked(s.why_not.get('adt', 'no device tree'))


def check_adt_prop(s, c):
    value = adt_value(s, c['node'], c['prop'])
    where = f'{c["node"]} {c["prop"]}'
    if value is None:
        return False, f'{where}: not in the device tree'
    if 'equals' in c:
        return text_of(value) == c['equals'], f'{where} = "{text_of(value)}"' + ('' if text_of(value) == c['equals'] else f' (take25: "{c["equals"]}")')
    if c.get('nonempty'):
        return len(value.strip(b'\0')) > 0, f'{where}: {len(value)} bytes'
    return True, f'{where}: {len(value)} bytes'


def check_adt_props(s, c):
    bad = []
    for prop, want in c.get('equal', {}).items():
        value = adt_value(s, c['node'], prop)
        if value is None:
            bad.append(f'{prop} absent')
        elif text_of(value) != want:
            bad.append(f'{prop} = "{text_of(value)}", not "{want}"')
    for prop in c.get('present', []):
        if adt_value(s, c['node'], prop) is None:
            bad.append(f'{prop} absent')
    n = len(c.get('equal', {})) + len(c.get('present', []))
    return not bad, f'{c["node"]}: ' + ('; '.join(bad) if bad else f'{n} properties')


def check_adt_node(s, c):
    if 'adt' in s.have:
        return c['node'] in s.have['adt'], c['node'] + ('' if c['node'] in s.have['adt'] else ': no such node in the device tree')
    if 'adt_raw' in s.have:
        leaf = c['node'].rsplit('/', 1)[1].encode() + b'\0'
        record = b'name'.ljust(32, b'\0') + struct.pack('<I', len(leaf)) + leaf
        ok = s.have['adt_raw'].find(record) >= 0
        return ok, c['node'] + ('' if ok else ': no such node in the Image\'s device tree')
    raise Unchecked(s.why_not.get('adt', 'no device tree'))


def check_strings(s, c, key):
    value = s.get(key)
    buf, spans = value if isinstance(value, tuple) else (value, [])
    missing = [w for w in c['all'] if find_outside(buf, w.encode(), spans) < 0]
    return not missing, ('not in the binary: ' + ', '.join(f'`{m}`' for m in missing)) if missing else f'{len(c["all"])} strings'


def check_addon_entries(s, c):
    names = {n for n, _, _ in s.get('addon')}
    missing = [n for n in c['all'] if n not in names]
    return not missing, ('not in the addon: ' + ', '.join(missing)) if missing else f'{len(c["all"])} entries'


def cdhashes_of(s):
    macho = macho_module()
    if macho is None:
        raise Unchecked('userland/roottweak/macho.py not found: the CDHashes cannot be computed')
    found = addon_cdhashes(s.get('addon'), macho)
    broken = [f'{n} ({why})' for n, h, why in found if h is None]
    if broken:
        return None, 'unsigned or unreadable Mach-O: ' + ', '.join(broken)
    return found, None


def check_addon_in_trust(s, c):
    found, why = cdhashes_of(s)
    if found is None:
        return False, why
    trusted = s.get('trust')
    missing = [f'{n} {h}' for n, h, _ in found if h not in trusted]
    return not missing, ('not in the trust list: ' + '; '.join(missing)) if missing else f'{len(found)} Mach-Os, all in the trust list'


def check_image_has_addon(s, c):
    s.get('image')
    if 'addon' not in s.have:
        return False, s.why_not.get('addon', 'no addon')
    return True, f'{len(s.have["addon"])} entries at 0x{s.have["addon_at"]:x}'


def check_image_holds_addon_cdhashes(s, c):
    img = s.get('image')
    found, why = cdhashes_of(s)
    if found is None:
        return False, why
    # the addon's entries are deflated, so a CDHash's 20 bytes in the Image are a trust cache's (take25's build.sh checked so)
    missing = [f'{name} {h}' for name, h, _ in found if img.find(bytes.fromhex(h)) < 0]
    return not missing, ('not in the Image\'s trust caches: ' + '; '.join(missing)) if missing else f'{len(found)} Mach-Os, all trusted by the Image'


def slug(entry):
    return re.sub(r'^\d+[a-z]?-', '', os.path.basename(entry).removesuffix('.patch'))


def read_series(path):
    with open(path, errors='replace') as f:
        return [slug(line.strip()) for line in f if line.strip() and not line.lstrip().startswith('#')]


def check_series_slugs(s, c):
    have = set(s.get('series'))
    missing = [w for w in c['all'] if w not in have]
    return not missing, ('not in the series: ' + ', '.join(missing)) if missing else f'{len(c["all"])} patches'


def check_flags(s, c):
    argv = s.get('vmboot')
    missing = []
    for want in c['all']:
        flag, _, value = want.partition(' ')
        hits = [i for i, a in enumerate(argv) if a == flag or a.startswith(flag + '=')]
        if not hits:
            missing.append(want)
        elif value:
            got = [argv[i].split('=', 1)[1] if '=' in argv[i] else (argv[i + 1] if i + 1 < len(argv) else None) for i in hits]
            if value not in got:
                missing.append(f'{want} (given: {flag} {got[-1]})')
    return not missing, ('not in vm-boot\'s options: ' + ', '.join(missing)) if missing else ' '.join(c['all'])


def git(tree, *args):
    return subprocess.run(['git', '-C', tree, '-c', 'core.fileMode=false', *args], capture_output=True, text=True)


def is_ancestor(repo, old, new):
    """True, False, or a text saying why git could not tell."""
    for rev in (old, new):
        if git(repo, 'cat-file', '-e', rev + '^{commit}').returncode != 0:
            return f'{rev[:12]} is not a commit of {repo}'
    r = git(repo, 'merge-base', '--is-ancestor', old, new)
    return r.returncode == 0 if r.returncode in (0, 1) else (r.stderr.strip() or 'git failed')


def check_git_ancestor(s, c):
    tree = s.get('tree')
    r = is_ancestor(tree, c['commit'], 'HEAD')
    head = git(tree, 'rev-parse', '--short', 'HEAD').stdout.strip()
    if r is True:
        return True, f'HEAD {head} descends from {c["commit"][:7]}'
    return False, f'HEAD {head} does not descend from {c["commit"][:7]}' if r is False else str(r)


def check_tree_file_strings(s, c):
    path = os.path.join(s.get('tree'), c['file'])
    if not os.path.isfile(path):
        return False, f'{c["file"]}: not in the tree'
    with open(path, errors='replace') as f:
        text = f.read()
    missing = [w for w in c['all'] if w not in text]
    return not missing, f'{c["file"]}: ' + ('without ' + ', '.join(missing) if missing else f'{len(c["all"])} strings')


def check_tree_globs(s, c):
    tree = s.get('tree')
    missing = [g for g in c['all'] if not glob.glob(os.path.join(tree, g))]
    return not missing, ('not in the tree: ' + ', '.join(missing)) if missing else f'{len(c["all"])} files'


def check_tree_series(s, c):
    s.get('tree')
    if 'series' not in s.have:
        return False, 'kernel/patches/oneios-hosted/series: not in the tree'
    return True, f'{len(s.have["series"])} patches (the series component names what is missing)'


def check_build_json_ancestor(s, c):
    path, repo = s.get('kernel_build_json')
    try:
        with open(path) as f:
            value = json.load(f)
        for key in c['key'].split('.'):
            value = value[key]
    except (OSError, ValueError, KeyError, TypeError) as e:
        return False, f'{path}: no {c["key"]} ({e})'
    r = is_ancestor(repo, c['commit'], str(value))
    if r is True:
        return True, f'{c["key"]} {str(value)[:7]} descends from {c["commit"][:7]}'
    return False, (f'{c["key"]} {str(value)[:7]} does not descend from {c["commit"][:7]}: built from a tree without take19-25\'s work'
                   if r is False else f'{c["key"]} {str(value)[:12]}: {r}')


def check_sha256_known(s, c):
    files = s.get('hostfiles')
    lines, bad = [], False
    for role, known in c['known'].items():
        if role not in files:
            continue
        path = files[role]
        if not os.path.isfile(path):
            lines.append(f'{role} {path}: not on this machine')
            bad = True
            continue
        digest = sha256(load(path))
        if digest in known:
            lines.append(f'{role} = {known[digest]}')
        else:
            lines.append(f'{role} {path}: sha256 {digest[:16]} is not a validated binary ({", ".join(known.values())})')
            bad = True
    if not lines:
        raise Unchecked('no --virgl, --bridgectl, --wifictl or --bridge in vm-boot\'s options')
    return not bad, '; '.join(lines)


CHECKS = {
    'bootargs_tokens': check_bootargs_tokens, 'bootarg': check_bootarg, 'bootargs_max_bytes': check_bootargs_max_bytes,
    'adt_prop': check_adt_prop, 'adt_props': check_adt_props, 'adt_node': check_adt_node,
    'addon_entries': check_addon_entries, 'addon_in_trust': check_addon_in_trust,
    'image_has_addon': check_image_has_addon, 'image_holds_addon_cdhashes': check_image_holds_addon_cdhashes,
    'series_slugs': check_series_slugs, 'flags': check_flags, 'git_ancestor': check_git_ancestor,
    'tree_file_strings': check_tree_file_strings, 'tree_globs': check_tree_globs, 'tree_series': check_tree_series,
    'build_json_ancestor': check_build_json_ancestor, 'sha256_known': check_sha256_known,
}


def run_item(subject, group, item):
    """(status, detail): status is PASS, MISSING or UNCHECKED."""
    c = item['check']
    key = item.get('input', group['input'])
    try:
        if c['kind'] == 'strings':
            ok, detail = check_strings(subject, c, key)
        else:
            subject.get(key)
            ok, detail = CHECKS[c['kind']](subject, c)
    except Unchecked as e:
        return 'UNCHECKED', str(e)
    return ('PASS' if ok else 'MISSING'), detail


# --- waivers ------------------------------------------------------------------------------------------------------

def read_waivers(args, ids):
    """{id: reason}; a pattern must stay inside one component and carry a reason."""
    raw = []
    for text in args.waive or []:
        raw.append(text)
    env = os.environ.get('ONEIOS_BASELINE_WAIVE', '')
    raw += [t for t in env.split(';') if t.strip()]
    for path in [p for p in ([args.waivers] if args.waivers else []) + [os.environ.get('ONEIOS_BASELINE_WAIVERS', '')] if p]:
        try:
            with open(path) as f:
                raw += [line.strip() for line in f if line.strip() and not line.lstrip().startswith('#')]
        except OSError as e:
            die(f'waivers {path}: {e}')
    out = {}
    for text in raw:
        pattern, sep, reason = text.partition('=')
        pattern, reason = pattern.strip(), reason.strip()
        if not sep or len(reason) < 8:
            die(f'waiver `{text}`: write ID=REASON, the reason in words (8 characters or more)')
        if '.' not in pattern or pattern.split('.', 1)[0].strip('*?[]') == '':
            die(f'waiver `{pattern}`: name one item, or a glob inside one component (e.g. kernel.gpu-*)')
        hits = [i for i in ids if fnmatch.fnmatchcase(i, pattern)]
        if not hits:
            die(f'waiver `{pattern}`: no such item in the baseline (--list names them)')
        for i in hits:
            out[i] = reason
    return out


# --- main ---------------------------------------------------------------------------------------------------------

def loose_subject(a):
    """The subject made of the files given beside the Images (None when there are none)."""
    s = Subject('the files given')
    if a.kernel:
        s.have['kernel'] = (load(a.kernel), [])
        s.notes.append(f'  kernel  {a.kernel}: {len(s.have["kernel"][0])} bytes, sha256 {sha256(s.have["kernel"][0])[:16]}')
        sidecar = a.kernel + '.build.json'
        if os.path.isfile(sidecar):
            s.have['kernel_build_json'] = (sidecar, a.repo)
        else:
            s.why_not['kernel_build_json'] = f'no {os.path.basename(sidecar)} beside the kernel: the tree it was built from is not recorded'
    if a.addon:
        try:
            take_addon(s, read_addon(load(a.addon)), a.addon)
        except (ValueError, zlib.error) as e:
            die(f'{a.addon}: {e}')
        s.notes.append(f'  addon   {a.addon}: {len(s.have["addon"])} entries, sha256 {sha256(load(a.addon))[:16]}')
    if a.trust:
        try:
            with open(a.trust) as f:
                s.have['trust'] = set(json.load(f)['cdhashes'])
        except (OSError, ValueError, KeyError) as e:
            die(f'{a.trust}: {e}')
        s.notes.append(f'  trust   {a.trust}: {len(s.have["trust"])} CDHashes')
    for key, path in (('plugin', a.plugin), ('turnip', a.turnip)):
        if path:
            s.have[key] = (load(path), [])
            s.notes.append(f'  {key:7} {path}: sha256 {sha256(s.have[key][0])[:16]}')
    for key, path in (('tool', a.tool), ('loader', a.loader)):
        if path:
            s.have[key] = (load(path), [])
            s.notes.append(f'  {key:7} {path}: sha256 {sha256(s.have[key][0])[:16]}')
    if a.vmboot_args is not None:
        argv = shlex.split(a.vmboot_args)
        s.have['vmboot'] = argv
        files = {}
        for role in ('virgl', 'bridgectl', 'wifictl', 'bridge'):
            hits = [i for i, x in enumerate(argv) if x == '--' + role]
            if hits and hits[-1] + 1 < len(argv):
                files[role] = argv[hits[-1] + 1]
        s.have['hostfiles'] = files
        if 'bridgectl' in files and os.path.isfile(files['bridgectl']):
            s.have['bridgectl'] = (load(files['bridgectl']), [])
        else:
            s.why_not['bridgectl'] = 'no --bridgectl file in vm-boot\'s options on this machine'
        s.notes.append(f'  vm-boot {len(argv)} words')
    if a.series:
        try:
            s.have['series'] = read_series(a.series)
        except OSError as e:
            die(f'{a.series}: {e}')
        s.notes.append(f'  series  {a.series}: {len(s.have["series"])} patches')
    if a.tree:
        if not os.path.isdir(a.tree):
            die(f'{a.tree}: not a folder')
        s.have['tree'] = a.tree
        series = os.path.join(a.tree, 'kernel', 'patches', 'oneios-hosted', 'series')
        if 'series' not in s.have and os.path.isfile(series):
            s.have['series'] = read_series(series)
        s.notes.append(f'  tree    {a.tree}: HEAD {git(a.tree, "rev-parse", "--short", "HEAD").stdout.strip() or "?"}')
    return s if s.have else None


def main(argv=None):
    p = argparse.ArgumentParser(prog='baseline-check.py', description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--baseline', default=BASELINE)
    p.add_argument('--image', action='append', default=[])
    p.add_argument('--adt')
    for name in ('kernel', 'addon', 'trust', 'plugin', 'turnip', 'tool', 'loader', 'series', 'tree'):
        p.add_argument('--' + name)
    p.add_argument('--set')
    p.add_argument('--profile', choices=('parity', 'take25'), default='parity')
    p.add_argument('--vmboot-args')
    p.add_argument('--repo', default=None, help='the git repository that knows the commits (default: this checker\'s)')
    p.add_argument('--require', default='')
    p.add_argument('--waive', action='append')
    p.add_argument('--waivers')
    p.add_argument('--expect-missing')
    p.add_argument('--list', action='store_true')
    p.add_argument('--json')
    p.add_argument('-v', '--verbose', action='store_true')
    a = p.parse_args(argv)
    if a.repo is None:
        a.repo = next((r for r in (REPO, os.environ.get('ONEIOS_REPO', ''))
                       if r and os.path.exists(os.path.join(r, '.git'))), REPO)
    try:
        with open(a.baseline) as f:
            base = json.load(f)
    except (OSError, ValueError) as e:
        die(f'{a.baseline}: {e}')
    groups = base['groups']
    if a.profile == 'take25':
        groups = [dict(g, items=[i for i in g['items'] if not i.get('gain')]) for g in groups]
        groups = [g for g in groups if g['items']]
    if a.set:
        d = a.set
        if not os.path.isfile(os.path.join(d, 'kernel.kc')):
            subs = [x for x in sorted(glob.glob(os.path.join(d, '*', 'kernel.kc')))]
            if len(subs) != 1:
                die(f'--set {d}: no kernel.kc in it or in one folder under it')
            d = os.path.dirname(subs[0])
        a.kernel = a.kernel or os.path.join(d, 'kernel.kc')
        if not a.addon and os.path.isfile(os.path.join(d, 'kernel.kc.gpuaddon')):
            a.addon = os.path.join(d, 'kernel.kc.gpuaddon')
        if not a.trust:
            a.trust = os.path.join(d, 'overlay', 'userland', 'owner-trust.json')
    ids = [i['id'] for g in groups for i in g['items']]
    if a.list:
        for g in groups:
            print(f'{g["component"]} (owner {g["owner"]}; needs {g["input"]})')
            for i in g['items']:
                print(f'  {i["id"]:38} {"gain " if i.get("gain") else ""}{i["what"]} [{i.get("since", "?")}]')
        return 0
    components = [g['component'] for g in groups]
    require = [c for c in a.require.split(',') if c]
    for c in require:
        if c not in components:
            die(f'--require {c}: the components are {", ".join(components)}')
    waived = read_waivers(a, ids)
    subjects = [subject_of_image(path, a.adt if len(a.image) == 1 else None) for path in a.image]
    loose = loose_subject(a)
    if loose:
        subjects.append(loose)
    if not subjects:
        die('nothing to check: give --image, --kernel, --addon, --tool, --vmboot-args, --loader, --series or --tree (-h)')

    print(f'OneiOS baseline check: {os.path.relpath(a.baseline)} of {base.get("updated", "?")}, profile {a.profile}'
          f' ({"take25 + gains" if a.profile == "parity" else "take25 only, gains left out"}), {len(ids)} items')
    results = []                                 # (subject label, group, item, status, detail)
    for s in subjects:
        print(f'\n{s.label}')
        for line in s.notes:
            print(line)
        for g in groups:
            for item in g['items']:
                status, detail = run_item(s, g, item)
                results.append((s.label, g, item, status, detail))

    # an item checked on several subjects: MISSING on any of them is missing; unchecked only when no subject could check it
    by_id = {}
    for label, g, item, status, detail in results:
        by_id.setdefault(item['id'], []).append((label, g, item, status, detail))
    missing, unchecked, passed, advisory = [], [], [], []
    for item_id in ids:
        rows = by_id[item_id]
        g, item = rows[0][1], rows[0][2]
        level = item.get('level', g.get('level', 'required'))
        bad = [r for r in rows if r[3] == 'MISSING']
        done = [r for r in rows if r[3] != 'UNCHECKED']
        if bad:
            (advisory if level == 'advisory' else missing).append((g, item, bad))
        elif not done:
            unchecked.append((g, item, rows))
        else:
            passed.append((g, item, done))

    print()
    for name in components:
        m = [x for x in missing if x[0]['component'] == name]
        u = [x for x in unchecked if x[0]['component'] == name]
        ok = [x for x in passed if x[0]['component'] == name]
        adv = [x for x in advisory if x[0]['component'] == name]
        total = len(m) + len(u) + len(ok) + len(adv)
        if not m and not ok and not adv:
            state = 'FAIL (required, not checked)' if name in require else 'not checked'
            print(f'{name:14} {state}: {u[0][2][0][4] if u else "no input"}')
            continue
        state = 'FAIL' if any(i['id'] not in waived for _, i, _ in m) or (name in require and any('input' not in i for _, i, _ in u)) else ('WAIVED' if m else 'PASS')
        print(f'{name:14} {state}: {len(ok)} of {total} there' + (f', {len(m)} MISSING' if m else '') + (f', {len(adv)} to look at' if adv else '') + (f', {len(u)} not checked' if u else ''))
        for g, item, rows in m:
            tag = 'WAIVED ' if item['id'] in waived else 'MISSING'
            print(f'  {tag} {item["id"]}: {item["what"]}')
            for label, _, _, _, detail in rows:
                print(f'          {detail}' + (f'  [{os.path.basename(label)}]' if len(subjects) > 1 else ''))
            print(f'          owner: {item.get("owner", g["owner"])}; restore: {item.get("restore", g["restore"])}')
            if item['id'] in waived:
                print(f'          waived: {waived[item["id"]]}')
        for g, item, rows in adv:
            print(f'  LOOK    {item["id"]}: {item["what"]}')
            for label, _, _, _, detail in rows:
                print(f'          {detail}')
        for g, item, rows in u:
            print(f'  ?       {item["id"]}: not checked: {rows[0][4]}')
        if a.verbose:
            for g, item, rows in ok:
                print(f'  ok      {item["id"]}: {rows[0][4]}')

    hard = [i['id'] for _, i, _ in missing if i['id'] not in waived]
    soft = [i['id'] for _, i, _ in missing if i['id'] in waived]
    # an item that asks for one more file (the addon's trust list) is not what --require means: the component's own input is
    unreq = [i['id'] for g, i, _ in unchecked if g['component'] in require and 'input' not in i]
    if a.json:
        with open(a.json, 'w') as f:
            json.dump({'baseline': base.get('updated'), 'missing': hard, 'waived': {i: waived[i] for i in soft},
                       'unchecked_required': unreq, 'unchecked': [i['id'] for _, i, _ in unchecked],
                       'advisory': [i['id'] for _, i, _ in advisory], 'passed': [i['id'] for _, i, _ in passed]}, f, indent=1)
            f.write('\n')
    if a.expect_missing is not None:
        want = sorted(x for x in a.expect_missing.split(',') if x)
        got = sorted(i['id'] for _, i, _ in missing)
        if want == got:
            print(f'\nEXPECTED: the {len(got)} missing items are exactly the ones named')
            return 0
        print(f'\nUNEXPECTED: missing but not named: {", ".join(sorted(set(got) - set(want))) or "-"}; '
              f'named but not missing: {", ".join(sorted(set(want) - set(got))) or "-"}')
        return 1
    print()
    if hard or unreq:
        print(f'RESULT: FAIL: {len(hard)} item(s) of the baseline are MISSING' + (f', {len(unreq)} required could not be checked' if unreq else '')
              + (f' ({len(soft)} more waived)' if soft else '') + '. Do not stage or boot this: restore them, or waive each one with its reason (--waive ID=REASON).')
        return 1
    print('RESULT: ' + (f'PASS with {len(soft)} waived item(s): ' + ', '.join(soft) if soft else 'PASS: nothing of the baseline is missing')
          + (f'; {len(advisory)} to look at' if advisory else ''))
    return 0


if __name__ == '__main__':
    sys.exit(main())

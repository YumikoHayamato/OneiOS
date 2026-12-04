#!/usr/bin/env python3
"""mk4: the boot addon and its owner trust list, with nothing taken silently (mk3.py's successor).

  python3 -I tools/mk4.py --base ADDON --plugin PLUGIN --trust-base JSON --artifact DIR --out-addon FILE --out-trust FILE
                          [--log FILE] [--no-oslog] [--no-glprobe] [--no-check] [--check-arg ARG ...]

  --base ADDON        the addon to start from: its apps and services are kept (take25's ALL-metal-apps.gpuaddon: 2048,
                      Bench, appreg). Its Feather.app, when it has one, is left out (the installer places Feather).
  --plugin PLUGIN     the Metal plug-in, said in words, never guessed: an NGPUADD2 addon whose
                      addons/NativeAdrenoMetal* entries are taken (a CI artifact's NativeAdrenoMetal.gpuaddon, or a whole
                      addon such as take25's), or the word `base` to keep --base's. mk3.py took whatever
                      NativeAdrenoMetal.gpuaddon lay beside the installer's files: on 2026-12-03 that replaced take24's
                      plug-in with one that had none of the Metal patches, and nobody was told.
  --trust-base JSON   the owner-trust.json to start from. Nothing leaves it: a CDHash it lists stays listed (mk3.py's
                      update dropped the plug-in generations it replaced, so an older plug-in put back was refused by
                      AMFI). take25's ALL-imageset/owner-trust.json has the four plug-in generations.
  --artifact DIR      the installer's CI artifact, unpacked: DIR/yumi-installer (YumiInstaller.app, yumi-installerd),
                      DIR/helpers (oneios-oslog, oslog.conf), DIR/glprobe (GLProbe.app). A NativeAdrenoMetal.gpuaddon in
                      it is NOT used unless --plugin names it.
  --out-addon/--out-trust  where the two results go (existing files are replaced)
  --log FILE          the lines printed, appended to FILE too (default: OUT_ADDON.mk4.log)
  --no-check          leave the baseline's checker out (tools/baseline-check.py; it runs by default and its failure is
                      this program's: exit status 1, the two files are still written for looking at)
  --check-arg ARG     one more argument for the checker (e.g. --check-arg=--waive --check-arg='metal.gles=no plug-in
                      has both lineages yet')

Needs userland/apps/appsaddon.py: this tree's, or the one of ONEIOS_REPO.
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN_PREFIX = 'addons/NativeAdrenoMetal'
LOG = []


def say(text=''):
    print(text)
    LOG.append(text)


def die(text):
    print('mk4: ' + text, file=sys.stderr)
    sys.exit(2)


def find_tree():
    """The tree that has userland/apps/appsaddon.py and the checker: this file's own, then ONEIOS_REPO."""
    for root in (os.path.dirname(HERE), os.environ.get('ONEIOS_REPO', '')):
        if root and os.path.isfile(os.path.join(root, 'userland', 'apps', 'appsaddon.py')):
            return root
    die('no userland/apps/appsaddon.py beside this script: set ONEIOS_REPO to a checkout that has it')


def find_checker(tree):
    for path in (os.environ.get('ONEIOS_BASELINE_CHECK', ''), os.path.join(HERE, 'baseline-check.py'),
                 os.path.join(tree, 'tools', 'baseline-check.py')):
        if path and os.path.isfile(path):
            return path
    return None


def read(path):
    try:
        with open(path, 'rb') as f:
            return f.read()
    except OSError as e:
        die(f'{path}: {e}')


def walk_app(app, top, exe):
    """The entries of an .app folder, named apps/<path under top>."""
    out = []
    for root, _, files in sorted(os.walk(app)):
        for name in sorted(files):
            path = os.path.join(root, name)
            out.append(('apps/' + os.path.relpath(path, top), 0o755 if name == exe else 0o644, read(path)))
    return out


def conf(*lines):
    return ('\n'.join(lines) + '\n').encode()


def main(argv=None):
    p = argparse.ArgumentParser(prog='mk4.py', description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ('base', 'plugin', 'trust-base', 'artifact', 'out-addon', 'out-trust'):
        p.add_argument('--' + name, required=True)
    p.add_argument('--log')
    p.add_argument('--no-oslog', action='store_true')
    p.add_argument('--no-glprobe', action='store_true')
    p.add_argument('--no-check', action='store_true')
    p.add_argument('--check-arg', action='append', default=[])
    a = p.parse_args(argv)
    tree = find_tree()
    sys.path.insert(0, os.path.join(tree, 'userland', 'apps'))
    import appsaddon as A

    def addon_of(path):
        try:
            return A.read_addon(read(path))
        except A.AddonError as e:
            die(f'{path}: {e}')

    def sha(data):
        return hashlib.sha256(data).hexdigest()

    say(f'mk4 {time.strftime("%Y-%m-%d %H:%M:%S")}: appsaddon of {tree}')
    base_blob = read(a.base)
    base = [e for e in addon_of(a.base) if not e[0].startswith('apps/Feather.app/')]
    say(f'base     {a.base}: {len(base)} entries kept, sha256 {sha(base_blob)[:16]}')

    # --- the plug-in: named, read, described ---
    if a.plugin == 'base':
        plugin = [e for e in base if e[0].startswith(PLUGIN_PREFIX)]
        where = f'the base\'s own ({a.base})'
    else:
        if not os.path.isfile(a.plugin):
            die(f'--plugin {a.plugin}: no such file (an NGPUADD2 addon, or the word `base`)')
        plugin = [e for e in addon_of(a.plugin) if e[0].startswith(PLUGIN_PREFIX)]
        where = f'{a.plugin} (sha256 {sha(read(a.plugin))[:16]})'
    if not any(n == PLUGIN_PREFIX + '.bundle/NativeAdrenoMetal' for n, _, _ in plugin):
        die(f'--plugin: no {PLUGIN_PREFIX}.bundle/NativeAdrenoMetal in {where}')
    base = [e for e in base if not e[0].startswith(PLUGIN_PREFIX)]
    say(f'PLUG-IN  {where}')
    for f in A.machos(plugin):
        data = next(d for n, _, d in plugin if A.guest_path(n) == f['path'])
        say(f'         {f["path"].rsplit("/", 1)[1]}: {len(data)} bytes, CDHash {f["cdhash"]} ({f["arch"]})')
    beside = os.path.join(a.artifact, 'NativeAdrenoMetal.gpuaddon')
    if os.path.isfile(beside) and os.path.abspath(beside) != os.path.abspath(a.plugin):
        say(f'         (the artifact has its own {beside}: NOT used, --plugin did not name it)')

    # --- the installer, the live log, GL Probe ---
    extra = []
    X = os.path.join(a.artifact, 'yumi-installer')
    if not os.path.isfile(os.path.join(X, 'yumi-installerd')) or not os.path.isdir(os.path.join(X, 'YumiInstaller.app')):
        die(f'--artifact {a.artifact}: no yumi-installer/yumi-installerd and yumi-installer/YumiInstaller.app in it')
    extra += walk_app(os.path.join(X, 'YumiInstaller.app'), X, 'YumiInstaller')
    daemon = '/private/var/ngpu/bin/yumi-installerd'
    extra += [
        ('bin/yumi-installerd', 0o755, read(os.path.join(X, 'yumi-installerd'))),
        ('oneios/services.d/yumi-installer.conf', 0o644, conf('# Yumi Installer engine', 'arg=' + daemon, 'arg=daemon', 'keepalive=1', 'throttle=5', 'bootstrap=1')),
        ('oneios/enabled/yumi-installer', 0o644, b'1\n'),
        ('oneios/services.d/yumi-installer-finalize.conf', 0o644, conf('# Yumi Installer finalize', 'arg=' + daemon, 'arg=finalize', 'keepalive=0', 'bootstrap=1')),
        ('oneios/enabled/yumi-installer-finalize', 0o644, b'1\n'),
        # the appinst test services of 2026-12-01: their enabled/ files stay on the Data store, so their confs are no-ops
        ('oneios/services.d/appinst-install.conf', 0o644, conf('# retired (Yumi Installer): prints the usage', 'arg=' + daemon, 'keepalive=0', 'bootstrap=0')),
        ('oneios/services.d/appinst-finalize.conf', 0o644, conf('# retired (Yumi Installer): prints the usage', 'arg=' + daemon, 'keepalive=0', 'bootstrap=0')),
    ]
    say(f'yumi     {X}: YumiInstaller.app, yumi-installerd, 2 services')
    # oneios-oslog: the unified log, live. The service is named oslog, never syslog (oneios-init would open
    # log/syslog.log for its stdout, the file the helper writes and rotates). The filter goes under /private/var/ngpu/etc:
    # the kernel's addon hook writes under /private/var/oneios only services.d/ and enabled/.
    H = os.path.join(a.artifact, 'helpers')
    if a.no_oslog:
        say('oslog    left out (--no-oslog)')
    else:
        for name in ('oneios-oslog', 'oslog.conf'):
            if not os.path.isfile(os.path.join(H, name)):
                die(f'{H}/{name} is not there: the artifact has no oneios-oslog (userland/helpers/build.sh makes it). '
                    'Take an artifact that has it, or say --no-oslog (the baseline then names addon.oslog missing)')
        extra += [
            ('bin/oneios-oslog', 0o755, read(os.path.join(H, 'oneios-oslog'))),
            ('etc/oslog.conf', 0o644, read(os.path.join(H, 'oslog.conf'))),
            ('oneios/services.d/oslog.conf', 0o644, conf(
                '# oneios-oslog: the unified log, live, into log/syslog.log (20 MB, then .1); status in log/oslog.log',
                'arg=/private/var/ngpu/bin/oneios-oslog', 'arg=-c', 'arg=/private/var/ngpu/etc/oslog.conf',
                'keepalive=1', 'throttle=30', 'bootstrap=1')),
            ('oneios/enabled/oslog', 0o644, b'1\n'),
        ]
        say(f'oslog    {H}: oneios-oslog, its filter, the service oslog')
    gp = os.path.join(a.artifact, 'glprobe', 'GLProbe.app')
    if a.no_glprobe or not os.path.isdir(gp):
        say('glprobe  ' + ('left out (--no-glprobe)' if a.no_glprobe else f'not in the artifact ({gp})'))
    else:
        extra += walk_app(gp, os.path.dirname(gp), 'GLProbe')
        say(f'glprobe  {gp}')

    try:
        entries = A.merge(A.merge(base, plugin), extra)
        blob = A.write_addon(entries)
        A.read_addon(blob)
        files = A.machos(entries)
    except A.AddonError as e:
        die(str(e))

    # --- the trust list: the base's, with every Mach-O of the addon added and nothing taken away ---
    try:
        trust = json.loads(read(a.trust_base))
        before = set(trust['cdhashes'])
    except (ValueError, KeyError) as e:
        die(f'{a.trust_base}: {e}')
    out = A.update_trust(trust, files)
    known = {(f.get('path'), f.get('cdhash')) for f in out['files']}
    out['files'] = [f for f in trust.get('files', []) if (f.get('path'), f.get('cdhash')) not in known] + out['files']
    out['cdhashes'] = sorted(before | set(out['cdhashes']))
    lost = before - set(out['cdhashes'])
    absent = [f for f in files if f['cdhash'] not in out['cdhashes']]
    if lost or absent:
        die(f'trust list: {len(lost)} CDHashes lost, {len(absent)} Mach-Os of the addon not listed (a bug: nothing written)')
    added = sorted(set(out['cdhashes']) - before)
    say(f'trust    {a.trust_base}: {len(before)} CDHashes kept, {len(added)} added = {len(out["cdhashes"])}')
    for f in files:
        say(f'         {f["cdhash"]} {"new " if f["cdhash"] in added else "    "}{f["arch"]:7} {f["path"]}')

    for path, data in ((a.out_addon, blob), (a.out_trust, A.dump_json(out))):
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(data)
    say(f'addon    {a.out_addon}: {len(entries)} entries, {len(blob)} bytes, sha256 {sha(blob)[:16]}')
    say(f'         {a.out_trust}: sha256 {sha(A.dump_json(out))[:16]}')

    rc = 0
    if a.no_check:
        say('baseline NOT CHECKED (--no-check)')
    else:
        checker = find_checker(tree)
        if checker is None:
            say('baseline FAIL: no tools/baseline-check.py (ONEIOS_BASELINE_CHECK): the addon is not checked, so it is not good to stage')
            rc = 1
        else:
            cmd = [sys.executable, '-I', checker, '--addon', a.out_addon, '--trust', a.out_trust,
                   '--require', 'metal,turnip,addon'] + a.check_arg
            say('baseline ' + ' '.join(cmd))
            sys.stdout.flush()
            done = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            say(done.stdout.rstrip())
            rc = 1 if done.returncode else 0
    log = a.log or a.out_addon + '.mk4.log'
    with open(log, 'a') as f:
        f.write('\n'.join(LOG) + '\n\n')
    return rc


if __name__ == '__main__':
    sys.exit(main())

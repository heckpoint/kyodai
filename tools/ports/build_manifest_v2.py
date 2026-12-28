#!/usr/bin/env python3
"""
Kyodai Ports Manifest Builder v2 (offline / authoring-time).
Produces self-contained per-build execution plans from RecompLauncher + Quiver catalogs
plus verified zip central-directory / embedded-manifest scans (scan_zips.py).

Invariants:
- Every entry in port["builds"] has an exact pinned download URL on an official release host
  and a 64-hex SHA-256. Unpinned pattern-only fallbacks are kept only in port["unpinned_patterns"].
- Within a single build, inputs, args, rom_delivery, executable_candidates and setup_tier
  all belong to ONE coherent delivery plan (never mixed across sources).
- executable_candidates on .zip builds are verified present in that exact archive's central directory.
- Desktop formats: .zip, .7z, .tar.gz, .tar.xz, .tar.zst, .AppImage only (no .msi / installer .exe / flatpak / dmg).
- Android formats: .apk only, arm64-v8a compatible where ABI metadata is known, non-VR.
- Virustotal: RL pinned files require green or reviewed-yellow; Quiver pins require non-withdrawn verified
  releases with sha256 checksum and no unverifiedChecksum (tampered upstream).
"""

import json, re, os, fnmatch, urllib.parse
from collections import Counter, defaultdict
from difflib import SequenceMatcher
from datetime import datetime, timezone

BASE = "/home/carter/.opencode/plan/port_manifest_build"
OUT_DIR = "/home/carter/.opencode/plan"

snap = json.load(open(f"{BASE}/raw_snapshots.json"))
q_details = json.load(open(f"{BASE}/quiver_details.json"))
q_rels = json.load(open(f"{BASE}/quiver_releases.json"))
q_sfs = json.load(open(f"{BASE}/quiver_setup_files.json"))
zip_scan_path = f"{BASE}/zip_scan_results.json"
zip_scan = json.load(open(zip_scan_path)) if os.path.exists(zip_scan_path) else {}
zip_by_low = {u.lower(): (u, v) for u, v in zip_scan.items() if isinstance(v, dict) and 'entries' in v}
lin_scan_path = f'{BASE}/linux_elf_scan.json'
lin_scan = json.load(open(lin_scan_path)) if os.path.exists(lin_scan_path) else {}
nested_path = f'{BASE}/nested_scan.json'
nested_scan = json.load(open(nested_path)) if os.path.exists(nested_path) else {}
# Additional official GitHub stable-release assets and full-archive scans. These
# supplement (never replace) RL/Quiver verification and are optional caches.
direct_release_path = f'{BASE}/github_release_candidates.json'
direct_releases = json.load(open(direct_release_path)) if os.path.exists(direct_release_path) else {}
archive_scan_path = f'{BASE}/archive_scan_results.json'
archive_scans = json.load(open(archive_scan_path)) if os.path.exists(archive_scan_path) else {}

rl_apps = snap['rl']
rl_and_apps = snap['rl_android']
q_apps = snap['quiver']

KYODAI_SLUGS = set("3do arcade atari2600 lynx atomiswave c64 dos dc fds g-and-w gb gba gbc msx naomi naomi2 neogeoaes neo-geo-pocket-color 3ds n64 nds nes ngc win3x pico8 psx ps2 ps3 ps4 psp psvita sega32 segacd gamegear sms genesis saturn sg1000 snes tg16 turbografx-cd virtualboy wii wiiu switch xbox xbox360".split())

CONSOLE_MAP = {
    "n64": "n64", "ps1": "psx", "psx": "psx", "ps2": "ps2", "ps3": "ps3", "ps4": "ps4",
    "psp": "psp", "vita": "psvita", "psvita": "psvita",
    "x360": "xbox360", "xbox": "xbox", "og xbox": "xbox",
    "gc": "ngc", "gcn": "ngc", "ngc": "ngc", "wii": "wii", "wiiu": "wiiu",
    "switch": "switch", "snes": "snes", "nes": "nes", "fds": "fds",
    "gb": "gb", "gbc": "gbc", "gba": "gba", "ds": "nds", "nds": "nds", "3ds": "3ds",
    "genesis": "genesis", "gen": "genesis", "megadrive": "genesis",
    "sms": "sms", "gg": "gamegear", "gamegear": "gamegear",
    "s32x": "sega32", "32x": "sega32", "segacd": "segacd", "pce": "tg16", "tg16": "tg16",
    "saturn": "saturn", "dc": "dc", "dreamcast": "dc", "vb": "virtualboy", "virtualboy": "virtualboy",
    "arcade": "arcade", "atari2600": "atari2600", "3do": "3do", "c64": "c64", "lynx": "lynx",
    "amiga": None, "ami": None, "cdi": None, "ps5": None, "xone": None, "xsx": None, "switch2": None,
    "pc": None, "other": None, "mobile": None, "": None, None: None,
}

ROM_EXTRA_ROLES = {'key', 'dlc', 'update', 'other'}
PORTABLE_RE = re.compile(r'\.(zip|7z|tar\.gz|tar\.xz|tar\.zst|appimage)$', re.I)
BAD_ENV_KEYS = {'PATH', 'HOME', 'USER', 'SHELL', 'LD_PRELOAD', 'LD_LIBRARY_PATH', 'PYTHONPATH', 'TEMP', 'TMP', 'TMPDIR'}
# These projects publish APKs, but their Android setup depends on native data
# prepared on a PC and imported separately. Keep their verified desktop builds
# without advertising an untested one-tap Android stage flow.
DEFERRED_ANDROID_REPOS = {'gminustwo/polterscreen'}

TOOL_WORDS = ('patcher', 'extractor', 'converter', 'tool', 'server', 'dedicated', 'editor', 'config', 'settings',
              'shader', 'translator', 'compiler', 'launcher_gui', 'updater', 'installer', 'unins', 'crash', 'report')


def is_portable_desktop(name):
    if not name or not isinstance(name, str):
        return False
    low = name.lower()
    if not PORTABLE_RE.search(low):
        return False
    if any(low.endswith(x) for x in ('.sha256', '.sha1', '.sig', '.asc')):
        return False
    if re.search(r'(?:[-_.])(source|src|symbols|pdb)(?:[-_.]|\.)', low):
        return False
    return True


def is_apk(name):
    if not isinstance(name, str) or not name.lower().endswith('.apk'):
        return False
    low = name.lower()
    return not ('quest' in low or 'pico' in low)


def vt_ok(f):
    if not isinstance(f, dict):
        return False
    return f.get('scan') == 'green' or (f.get('scan') == 'yellow' and f.get('reviewed') is True)


def norm_repo(r, provider='github'):
    if not r or not isinstance(r, str):
        return None
    r = r.strip().lower()
    if r.startswith('https://github.com/'):
        r = r[len('https://github.com/'):]
    if r.startswith('https://gitlab.com/'):
        return 'gitlab:' + r[len('https://gitlab.com/'):].removesuffix('.git').strip('/')
    r = r.removesuffix('.git').strip('/')
    if r.count('/') == 1 and not any(c in r for c in ' ?#\\'):
        return r
    if provider == 'gitlab' and '/' in r:
        return 'gitlab:' + r
    return None


def repo_orig_case(r):
    if not r or not isinstance(r, str):
        return None
    r = r.strip()
    if r.startswith('https://github.com/'):
        r = r[len('https://github.com/'):]
    r = r.removesuffix('.git').strip('/')
    return r if r.count('/') == 1 else None


def gh_url(repo, tag, filename):
    return f"https://github.com/{repo}/releases/download/{urllib.parse.quote(str(tag), safe='')}/{urllib.parse.quote(filename, safe='')}"


def norm_text(t):
    t = (t or '').lower()
    t = re.sub(r'\([^)]*\)|\[[^\]]*\]', ' ', t)
    t = re.sub(r'[^a-z0-9 ]+', ' ', t)
    return ' '.join(w for w in t.split() if w not in ('the', 'a', 'an', 'of', 'and'))


def sim(a, b):
    a, b = norm_text(a), norm_text(b)
    if not a or not b:
        return 0.0
    return SequenceMatcher(None, a, b).ratio()


def clean_env(env):
    out = {}
    if isinstance(env, dict):
        for k, v in env.items():
            if not isinstance(k, str) or not isinstance(v, str):
                continue
            if k in BAD_ENV_KEYS or k.startswith('RECOMPLAUNCHER_'):
                continue
            out[k] = v.replace('{install}', '{port_dir}').replace('{data}', '{port_data}')
    return out


def clean_obj(obj):
    if isinstance(obj, str):
        return obj.replace('{install}', '{port_dir}').replace('{data}', '{port_data}')
    if isinstance(obj, list):
        return [clean_obj(x) for x in obj]
    if isinstance(obj, dict):
        return {k: clean_obj(v) for k, v in obj.items()}
    return obj


def finalize_match_level(inp):
    m = inp['match']
    if m['sha1']:
        inp['match_level'] = 'sha1'
    elif m['sha256']:
        inp['match_level'] = 'sha256'
    elif m['crc32']:
        inp['match_level'] = 'crc32'
    elif m['ids'] or m['n64_id'] or m['iso9660']:
        inp['match_level'] = 'id'
    else:
        inp['match_level'] = 'extension'


def normalize_rl_input(i):
    formats = i.get('formats') if isinstance(i.get('formats'), list) else [{'type': 'file'}]
    exts, file_ok, folder_ok = set(), False, False
    for f in formats:
        if not isinstance(f, dict):
            continue
        t = f.get('type', 'file')
        if t == 'file':
            file_ok = True
            for e in f.get('extensions') or []:
                if isinstance(e, str):
                    exts.add(e.lstrip('.').lower())
        elif t == 'folder':
            folder_ok = True
    if not formats or (not file_ok and not folder_ok):
        file_ok = True
    chk = i.get('check') if isinstance(i.get('check'), dict) else {}
    crc = [{'value': str(d['crc32']).lower(), 'size': d.get('size'), 'label': d.get('name')}
           for d in (i.get('dumps') or []) if isinstance(d, dict) and d.get('crc32')]
    inp = {
        'id': str(i.get('id') or 'game'),
        'role': i.get('role') or 'game',
        'label': i.get('label') or 'Game ROM',
        'help': i.get('help'),
        'optional': bool(i.get('optional')),
        'file_ok': file_ok,
        'folder_ok': folder_ok,
        'extensions': sorted(exts),
        'match': {
            'sha1': [],
            'sha256': [],
            'crc32': crc,
            'ids': [str(x) for x in (chk.get('ids') or []) if isinstance(x, (str, int))],
            'n64_id': chk.get('n64_id') if isinstance(chk.get('n64_id'), str) else None,
            'iso9660': chk.get('iso9660') if isinstance(chk.get('iso9660'), str) else None,
            'file': chk.get('file') if isinstance(chk.get('file'), str) else None,
            'xdvdfs': chk.get('xdvdfs') if isinstance(chk.get('xdvdfs'), str) else None,
        },
        'match_level': 'extension',
    }
    finalize_match_level(inp)
    return inp


def normalize_q_sf_input(sf):
    exts = sorted({str(e).lstrip('.').lower() for e in (sf.get('extensions') or []) if e})
    m = {'sha1': [], 'sha256': [], 'crc32': [], 'ids': [], 'n64_id': None, 'iso9660': None, 'file': None, 'xdvdfs': None}
    for h in (sf.get('accepted') or []):
        if isinstance(h, dict) and h.get('value'):
            v = str(h['value']).lower()
            if h.get('algo') == 'sha1' and v not in m['sha1']:
                m['sha1'].append(v)
            elif h.get('algo') == 'sha256' and v not in m['sha256']:
                m['sha256'].append(v)
    for c in (sf.get('crc32') or []):
        if isinstance(c, dict) and c.get('value'):
            e = {'value': str(c['value']).lower(), 'size': c.get('size'), 'label': c.get('label')}
            if not any(x['value'] == e['value'] for x in m['crc32']):
                m['crc32'].append(e)
    kind_folder = sf.get('kind') == 'folder'
    inp = {
        'id': str(sf.get('id') or 'game'),
        'role': 'game',
        'label': sf.get('label') or 'Game ROM',
        'help': sf.get('prompt'),
        'optional': not bool(sf.get('required', True)),
        'file_ok': (not kind_folder) or bool(sf.get('orFolder')),
        'folder_ok': kind_folder or bool(sf.get('orFolder')),
        'extensions': exts,
        'match': m,
        'match_level': 'extension',
        '_qd': q_sf_delivery(sf),
    }
    finalize_match_level(inp)
    return inp


def q_sf_delivery(sf):
    root_map = {'app': 'port_dir', 'data': 'port_data', 'config': 'port_config', 'localData': 'port_localdata'}
    if sf.get('destination') and (sf.get('kind') != 'folder'):
        return {'via': 'copy', 'path': sf['destination'], 'base': root_map.get(sf.get('root') or 'app', 'port_dir'), 'as_given': bool(sf.get('as_given'))}
    if sf.get('flag'):
        return {'via': 'flag', 'flag': sf['flag']}
    if sf.get('positional'):
        return {'via': 'positional'}
    if sf.get('env'):
        return {'via': 'env', 'name': sf['env']}
    return None


def merge_sha_only(target_inps, donor_inps_with_hash):
    """Copy ONLY cryptographic hashes / crc32 dumps from donor inputs into target inputs on unambiguous matches."""
    donors = [d for d in donor_inps_with_hash if d['match']['sha1'] or d['match']['sha256'] or d['match']['crc32']]
    if not donors or not target_inps:
        return
    used = set()

    def apply(t, d):
        used.add(id(d))
        tm = t['match']
        for h in d['match']['sha1']:
            if h not in tm['sha1']:
                tm['sha1'].append(h)
        for h in d['match']['sha256']:
            if h not in tm['sha256']:
                tm['sha256'].append(h)
        for c in d['match']['crc32']:
            if not any(x['value'] == c['value'] for x in tm['crc32']):
                tm['crc32'].append(c)
        for e in d['extensions']:
            if e not in t['extensions']:
                t['extensions'].append(e)
        t['extensions'].sort()
        finalize_match_level(t)

    t_by_id = {t['id']: t for t in target_inps}
    for d in donors:
        if d['id'] in t_by_id:
            apply(t_by_id[d['id']], d)
    # portInput mapping from q setup files handled by donor id == input id only; single-to-single:
    rem_d = [d for d in donors if id(d) not in used]
    if len(rem_d) == 1 and len(target_inps) == 1:
        apply(target_inps[0], rem_d[0])


def get_profile_inputs(p):
    if not isinstance(p, dict):
        return []
    raw = []
    if isinstance(p.get('inputs'), list):
        raw = [i for i in p['inputs'] if isinstance(i, dict)]
    elif isinstance(p.get('game'), dict):
        g = dict(p['game'])
        g.setdefault('id', 'game')
        raw = [g]
    return [normalize_rl_input(i) for i in raw]


def clean_profile_config(p):
    out = []
    if isinstance(p, dict) and isinstance(p.get('config'), list):
        for c in p['config']:
            if isinstance(c, dict) and c.get('format') in ('ini', 'json', 'toml') and c.get('file'):
                out.append({
                    'id': c.get('id'),
                    'format': c['format'],
                    'files': clean_obj(c['file']),
                    'game_path': c.get('game_path'),
                    'ensure': clean_obj(c.get('ensure')),
                    'always': clean_obj(c.get('always')),
                    'new': clean_obj(c.get('new')),
                })
    return out


def clean_profile_prepare(p):
    if not (isinstance(p, dict) and isinstance(p.get('prepare'), dict) and p['prepare'].get('program')):
        return None
    pr = p['prepare']
    prog = pr['program']
    if isinstance(prog, str):
        prog = [prog]
    bad_prep = any(any(w in str(x).lower() for w in ('cmd.exe', '/bin/sh', 'bash', 'powershell', 'pwsh', 'python ')) for x in prog)
    if bad_prep:
        return None
    return {
        'programs': [str(x).replace('{install}', '{port_dir}').replace('{data}', '{port_data}') for x in prog],
        'args': clean_obj(pr.get('args') or []),
        'env': clean_env(pr.get('env')),
        'done': clean_obj(pr.get('done') or []),
        'label': pr.get('label'),
        'cwd': 'program_dir',
    }


# ---------- Executable verification & ranking against zip central directory ----------

COMPILER_INTERP_RE = re.compile(r'^(python[\d.]*|pydoc[\d.]*|node|nodejs|npm|npx|clang(\+\+)?(-\d+)?|clang-cpp.*|llvm-.*|gcc(-.*)?|g\+\+.*|ld(\.lld)?|lld-link|ninja|make|gmake|cmake|cc1.*|as|ar|ranlib|strip|objcopy|objdump|perl[\d.]*|ruby[\d.]*)$', re.I)


def is_bad_exe_name(bn):
    b = bn.lower()
    if COMPILER_INTERP_RE.match(bn):
        return True
    return bool(re.search(r'(unins\d*|uninstall|vc_redist|dxsetup|dotNetfx|crashhandler|crashreport|reportbug)', b))


SCRIPT_EXT_RE = re.compile(r'\.(py|pyc|pl|rb|js|mjs|vbs|ps1|bat|cmd)$', re.I)


def is_bad_fallback_exe(path):
    bn = path.split('/')[-1] if '/' in path else path
    low = bn.lower()
    if is_bad_exe_name(bn) or SCRIPT_EXT_RE.search(low):
        return True
    # Bare interpreters / compilers anywhere in path
    if COMPILER_INTERP_RE.match(bn):
        return True
    lowp = path.lower().replace('\\', '/')
    if re.search(r'/(installer|toolchain)(/|$)', lowp) or re.match(r'^(setup|installer|recomp[-_]?setup)[-_.]', low):
        return True
    return False


def tool_penalty(bn):
    low = bn.lower()
    stem = re.sub(r'\.(exe|sh|bat)$', '', low)
    score = 0
    for w in ('patcher', 'extractor', 'converter', 'server', 'dedicated', 'editor', 'config', 'settings', 'shader', 'translator', 'compiler', 'tool', 'updater'):
        if w in stem:
            score += 8
    return score


def find_executables_for_build(os_name, install_fmt, raw_patterns, name_hint, repo_hint, zip_entries, lin_info=None, nest_info=None):
    """Return (ordered executable_candidates relative to port_dir, exec_source).
    For .zip builds with zip_entries, ONLY returns paths verified in zip_entries.
    For AppImage returns AppRun first.
    """
    if install_fmt == 'appimage':
        # squashfs-root/AppRun always exists in unpacked AppImage
        extra = []
        for pat in raw_patterns:
            p = str(pat).lstrip('./')
            if p.startswith('squashfs-root/') and p not in extra and p != 'squashfs-root/AppRun':
                extra.append(p)
        return ['squashfs-root/AppRun'] + extra, 'appimage_apprun'

    # Clean patterns
    pats = []
    for pat in raw_patterns:
        if not pat or not isinstance(pat, str):
            continue
        p = pat.replace('{port_dir}/', '').replace('{install}/', '').replace('{data}/', 'port_data/').lstrip('./')
        if os_name == 'windows' and p.lower().endswith(('.sh', '.command', '.bat', '.cmd')):
            continue
        if os_name == 'linux' and p.lower().endswith(('.exe', '.bat', '.cmd')):
            continue
        if p not in pats:
            pats.append(p)

    if nest_info and nest_info.get('executables'):
        in_list_all = list(nest_info['executables'])
        exp_in = [e for e in in_list_all if any((e == p or os.path.basename(e) == p) for p in pats)]
        fb_in = [e for e in in_list_all if not is_bad_fallback_exe(e)]
        in_list = list(dict.fromkeys(exp_in + fb_in))
        ordered = []
        for pat in pats:
            for e in in_list:
                bn = os.path.basename(e)
                ok = (e == pat or bn == pat) or (('*' in pat or '?' in pat) and (fnmatch.fnmatch(bn, pat) or fnmatch.fnmatch(e, pat)))
                if ok and e not in ordered:
                    ordered.append(e)
        rem = [e for e in in_list if e not in ordered]
        rem.sort(key=lambda c: (tool_penalty(os.path.basename(c)), c.count('/')))
        ordered.extend(rem)
        return ordered[:8], 'inner_tar_verified'

    if os_name == 'linux' and lin_info and lin_info.get('executables'):
        lin_execs_all = [e for e in lin_info['executables'] if e]
        # Explicit manifest patterns may pick any lin_exec; fallback pool excludes interpreters/scripts
        explicit_lin = [e for e in lin_execs_all if any((e == p or os.path.basename(e) == p) for p in pats)]
        fb_lin = [e for e in lin_execs_all if not is_bad_fallback_exe(e) and not e.lower().endswith('.sh')]
        lin_execs = list(dict.fromkeys(explicit_lin + fb_lin))
        verified_set = set(lin_execs)
        ordered = []
        # first: explicit manifest patterns matched against verified executables
        for pat in pats:
            lowp = pat.lower()
            for e in lin_execs:
                bn = os.path.basename(e)
                ok = (e == pat or bn == pat)
                if ('*' in pat or '?' in pat):
                    ok = fnmatch.fnmatch(bn, pat) or fnmatch.fnmatch(e, pat)
                if ok and e not in ordered:
                    ordered.append(e)
        # supplement with verified ELF executables ranked by name similarity & tool penalty
        nh = norm_text(name_hint).replace(' ', '')
        rh = norm_text((repo_hint or '').split('/')[-1]).replace(' ', '')
        rem = []
        for e in lin_execs:
            if e in ordered or is_bad_fallback_exe(e):
                continue
            bn = os.path.basename(e)
            stem = norm_text(os.path.splitext(bn)[0]).replace(' ', '')
            sc = 0.0
            if nh and (stem == nh or (len(stem) >= 4 and (stem in nh or nh in stem))):
                sc += 30
            if rh and (stem == rh or (len(stem) >= 4 and (stem in rh or rh in stem))):
                sc += 20
            sc -= e.count('/') * 3
            sc -= tool_penalty(bn)
            if e.lower().endswith('.sh'):
                sc -= 25
            rem.append((sc, e))
        rem.sort(key=lambda x: -x[0])
        for _, e in rem:
            if e not in ordered:
                ordered.append(e)
        exec_kind = 'elf_verified_tar' if lin_info.get('type') == 'tar.gz' else 'elf_verified_zip'
        return ordered[:8], exec_kind

    if zip_entries is not None:
        # zip verified: paths are relative to hoisted port_dir
        files = [e['path'] for e in zip_entries if e.get('path') and not e['path'].endswith('/')]
        found = []
        for pat in pats:
            lowp = pat.lower()
            # 1) exact path match
            for f in files:
                cmp_f = f if os_name == 'linux' else f.lower()
                cmp_p = pat if os_name == 'linux' else lowp
                if cmp_f == cmp_p and f not in found and not is_bad_exe_name(os.path.basename(f)):
                    found.append(f)
            # 2) basename or glob match
            is_glob = ('*' in pat or '?' in pat)
            for f in files:
                bn = os.path.basename(f)
                if is_bad_exe_name(bn):
                    continue
                if COMPILER_INTERP_RE.match(bn) and COMPILER_INTERP_RE.match(os.path.basename(pat)):
                    continue
                if os_name == 'windows':
                    if not bn.lower().endswith('.exe'):
                        continue
                    ok = fnmatch.fnmatch(bn.lower(), lowp) if is_glob else (bn.lower() == lowp or ('/' in lowp and fnmatch.fnmatch(f.lower(), lowp)))
                else:
                    if bn.lower().endswith(('.so', '.txt', '.json', '.png', '.jpg', '.ini', '.toml', '.cfg', '.dll')) or '.so.' in bn.lower():
                        continue
                    # prefer +x entries for fallback, but pattern explicitly named in manifest is trusted
                    ok = fnmatch.fnmatch(bn, pat) if is_glob else (bn == pat or ('/' in pat and fnmatch.fnmatch(f, pat)))
                if ok and f not in found:
                    found.append(f)
        # Score remaining plausible executables in zip for fallback / supplement
        scored_extra = []
        nh = norm_text(name_hint).replace(' ', '')
        rh = norm_text((repo_hint or '').split('/')[-1]).replace(' ', '')
        for e in zip_entries:
            f = e['path']
            bn = os.path.basename(f)
            if f in found or is_bad_fallback_exe(f):
                continue
            if re.search(r'(^|/)(python[\d.]*|llvm|lib/python)(/|$)', f.lower()):
                # python subdir allowed only for game-like named exes, heavily penalized below
                pass
            low = bn.lower()
            if os_name == 'windows':
                if not low.endswith('.exe'):
                    continue
            else:
                # linux: accept executable-bit files or extensionless/AppRun/scripts in root or bin
                is_elfish = e.get('x') and not ('.so' in low) and '.' not in bn
                has_x_noext = e.get('x') and ('.so' not in low) and not low.endswith(('.json', '.txt', '.ini', '.cfg', '.toml', '.png', '.rml', '.xml', '.html'))
                if not (is_elfish or has_x_noext or low.endswith('.sh') or bn == 'AppRun'):
                    continue
            s = 0.0
            stem = norm_text(os.path.splitext(bn)[0]).replace(' ', '')
            if nh and (stem == nh or (len(stem) >= 4 and (stem in nh or nh in stem))):
                s += 30
            if rh and (stem == rh or (len(stem) >= 4 and (stem in rh or rh in stem))):
                s += 20
            s -= f.count('/') * 3  # prefer shallow
            s -= tool_penalty(bn)
            if low.endswith('.sh'):
                s -= 12
            scored_extra.append((s, f))
        scored_extra.sort(key=lambda x: -x[0])
        for _, f in scored_extra[:10]:
            if f not in found:
                found.append(f)
        return found[:8], 'zip_verified'

    # No zip scan (e.g. .tar.gz / .7z): use manifest patterns only (already OS filtered)
    return pats[:8], 'manifest_patterns' if pats else 'none'


# ---------- Build plans per OS asset ----------

def rl_asset_candidates(rl_a, os_name):
    """Return list of candidate desktop asset dicts for os_name (pinned only, or pattern flagged)."""
    out = []
    files = rl_a.get('files') or {}
    f = files.get(os_name)
    repo = repo_orig_case(rl_a.get('repo'))
    tag = rl_a.get('tag')
    if f and vt_ok(f) and is_portable_desktop(f.get('name')) and repo and tag:
        name = f['name']
        low = name.lower()
        # sanity OS naming check
        if not ((os_name == 'linux' and any(w in low for w in ('windows', 'win64', '-win', 'macos', '-mac')) and 'linux' not in low) or
                (os_name == 'windows' and any(w in low for w in ('linux', 'appimage', 'macos')))):
            out.append({
                'url': gh_url(repo, tag, name), 'name': name, 'sha256': str(f['sha256']).lower(),
                'size': None, 'arch': infer_arch(name), 'pin_source': 'recomp_launcher_vt',
                'release_tag': tag, 'virustotal': 'green' if f['scan'] == 'green' else 'reviewed_false_positive',
            })
    return out


def infer_arch(name, arch_meta=None):
    n = (name or '').lower()
    if arch_meta in ('arm64', 'aarch64') or 'arm64' in n or 'aarch64' in n:
        return 'arm64'
    return 'x86_64'


def q_asset_candidates(q, os_name):
    out = []
    if not q:
        return out
    for a in (q['rel'].get('assets') or []):
        u, fn = a.get('url') or '', a.get('filename') or ''
        host_ok = u.startswith('https://github.com/') or (q['provider'] == 'gitlab' and u.startswith('https://gitlab.com/'))
        if not host_ok or a.get('unverifiedChecksum'):
            continue
        chk = str(a.get('checksum') or '')
        if not chk.startswith('sha256:') or len(chk[7:]) != 64:
            continue
        a_os = a.get('os')
        if a_os not in (os_name, 'unknown') or not is_portable_desktop(fn):
            continue
        low = fn.lower()
        if os_name == 'linux' and any(w in low for w in ('win64', 'windows', 'win32', '-win.', 'macos', '-mac', 'osx')) and 'linux' not in low:
            continue
        if os_name == 'windows' and any(w in low for w in ('linux', 'macos', '-mac', 'appimage')):
            continue
        out.append({
            'url': u, 'name': fn, 'sha256': chk[7:].lower(), 'size': a.get('size'),
            'arch': infer_arch(fn, a.get('architecture')),
            'pin_source': 'quiver_verified', 'release_tag': q['rel'].get('version'),
            'virustotal': 'quiver_verified', 'os_exact': a_os == os_name,
        })
    out.sort(key=lambda c: (-c.get('os_exact', False), c['name']))
    return out


def direct_asset_candidates(repo_hint, os_name):
    """Official stable GitHub release assets with an attested SHA-256 digest.

    This is an authoring-time cache, not a runtime update channel. Filename OS
    hints are used only when Quiver/RL do not provide structured OS metadata.
    """
    if not repo_hint or repo_hint.startswith('gitlab:'):
        return []
    entry = direct_releases.get(repo_hint.lower())
    if not isinstance(entry, dict):
        return []
    out = []
    for a in entry.get('assets') or []:
        if not isinstance(a, dict):
            continue
        url, fn = a.get('url') or '', a.get('name') or ''
        sha = str(a.get('sha256') or '').lower()
        if not url.startswith('https://github.com/') or len(sha) != 64 or not re.match(r'^[0-9a-f]{64}$', sha):
            continue
        if not is_portable_desktop(fn):
            continue
        low = fn.lower()
        explicit_windows = any(w in low for w in ('windows', 'win64', 'win32', '-win.', '-win-'))
        explicit_linux = 'linux' in low or low.endswith('.appimage')
        explicit_mac = any(w in low for w in ('macos', '-mac.', '-mac-', 'osx'))
        if os_name == 'linux' and (explicit_windows or explicit_mac) and not explicit_linux:
            continue
        if os_name == 'windows' and (explicit_linux or explicit_mac):
            continue
        scan_rank = 15 if url.lower() in archive_scans or url.lower() in lin_scan or url.lower() in zip_by_low else 0
        out.append({
            'url': url, 'name': fn, 'sha256': sha, 'size': a.get('size'),
            'arch': infer_arch(fn), 'pin_source': 'github_release_digest',
            'release_tag': entry.get('release_tag'), 'virustotal': 'github_attested_sha256',
            'os_exact': (explicit_linux if os_name == 'linux' else explicit_windows),
            '_scan_rank': scan_rank,
        })
    return out


def build_profile_plan(profile, q_hash_inputs, source_label, release_matched, include_env_delivery=False):
    """Construct a ROM delivery plan from a recomplauncher.json-style profile."""
    inputs = get_profile_inputs(profile)
    # Merge SHA-1/SHA-256/CRC32 from Quiver setupFiles hashes only on unambiguous mapping
    if q_hash_inputs:
        merge_sha_only(inputs, q_hash_inputs)
    start = profile.get('start') or {}
    raw_args = start.get('args') or []
    base_args = clean_obj([a for a in raw_args if isinstance(a, str)])
    start_env = clean_env(start.get('env'))
    opens = start.get('opens')
    cfg_blocks = clean_profile_config(profile)
    prep = clean_profile_prepare(profile)

    args_input_ids = set()
    for a in base_args:
        for mm in re.finditer(r'\{input:([^}]+)\}', a):
            args_input_ids.add(mm.group(1))

    req_inputs = [i for i in inputs if not i.get('optional')]
    req_extra = [i for i in req_inputs if i['role'] in ROM_EXTRA_ROLES]
    req_folder_only = [i for i in req_inputs if i['folder_ok'] and not i['file_ok'] and i['role'] not in ROM_EXTRA_ROLES]
    rom_req = [i for i in req_inputs if i not in req_extra]

    rom_delivery = []
    used_channels = set()
    for inp in rom_req:
        iid = inp['id']
        if iid in args_input_ids:
            rom_delivery.append({'input_id': iid, 'via': 'template'})
            continue
        placed = False
        # start.env placeholders are real delivery channels. Without this,
        # multi-ROM ports such as Mario Party Trinity were incorrectly marked
        # guided because only the CLI ROM was counted. Enable it for verified
        # direct-release sources to avoid changing unrelated script-only plans.
        if include_env_delivery:
            for env_name, env_value in start_env.items():
                marker = '{input:' + iid + '}'
                if marker not in str(env_value):
                    continue
                key = ('env', env_name)
                if key not in used_channels:
                    rom_delivery.append({'input_id': iid, 'via': 'env', 'name': env_name})
                    used_channels.add(key)
                    placed = True
                    break
            if placed:
                continue
        qd = inp.get('_qd')
        if qd and qd.get('via') in ('copy', 'flag', 'positional', 'env'):
            key = ('copy', qd['base'], qd['path']) if qd['via'] == 'copy' else (qd['via'], qd.get('flag') or qd.get('name') or iid)
            if key not in used_channels:
                rom_delivery.append({'input_id': iid, **qd})
                used_channels.add(key)
                placed = True
        if not placed and rom_req and inp is rom_req[0]:
            c = next((c for c in cfg_blocks if c.get('game_path')), None)
            if c:
                rom_delivery.append({
                    'input_id': iid, 'via': 'config', 'game_path': c['game_path'],
                    'config_id': c.get('id'), 'format': c['format'], 'files': c['files'],
                })
                placed = True
        if not placed and prep and any('{input:' + iid + '}' in a for a in prep['args']):
            rom_delivery.append({'input_id': iid, 'via': 'prepare_input'})

    return {
        'source': source_label,
        'release_matched': release_matched,
        'inputs': inputs,
        'args': base_args,
        'rom_delivery': rom_delivery,
        'rom_req_count': len(rom_req),
        'requires_extra_files': bool(req_extra),
        'folder_only_required': bool(req_folder_only),
        'pre_launch_config': cfg_blocks,
        'prepare': prep,
        'environment': start_env,
        'opens': opens,
        'exec_patterns': start.get('program') or [],
        'profile':
            None,
    }


def build_quiver_plan(q_l):
    sfs = [s for s in (q_l.get('setupFiles') or []) if isinstance(s, dict)]
    inputs = [normalize_q_sf_input(s) for s in sfs]
    req_inputs = [i for i in inputs if not i.get('optional')]
    rom_delivery = []
    used = set()
    for inp in req_inputs:
        qd = inp.get('_qd')
        if qd:
            key = ('copy', qd['base'], qd['path']) if qd['via'] == 'copy' else (qd['via'], qd.get('flag') or qd.get('name') or inp['id'])
            if key not in used:
                rom_delivery.append({'input_id': inp['id'], **qd})
                used.add(key)
    return {
        'source': 'quiver_setup_files',
        'release_matched': False,
        'inputs': inputs,
        'args': [],
        'rom_delivery': rom_delivery,
        'rom_req_count': len(req_inputs),
        'requires_extra_files': False,
        'folder_only_required': any(i['folder_ok'] and not i['file_ok'] for i in req_inputs),
        'pre_launch_config': [],
        'prepare': None,
        'environment': {},
        'opens': 'game',
        'exec_patterns': [],
        'profile': None,
    }


def _prepare_uses_script(profile):
    prepare = profile.get('prepare') if isinstance(profile, dict) else None
    if not isinstance(prepare, dict):
        return False
    programs = prepare.get('program') or []
    if isinstance(programs, str):
        programs = [programs]
    return any(str(p).lower().endswith(('.cmd', '.bat', '.ps1', '.sh', '.py')) for p in programs)


def build_native_gui_plan(profile, source_label):
    """Use the project's verified native setup UI instead of executing scripts.

    Guided setup hosts may validate game folders, updates, keys, BIOS, and build
    tools themselves. Kyodai does not preflight those external dependencies.
    """
    start = profile.get('start') or {}
    return {
        'source': 'native_gui_setup',
        'release_matched': True,
        'inputs': [], 'args': clean_obj(start.get('args') or []),
        'rom_delivery': [], 'rom_req_count': 0,
        'requires_extra_files': False, 'folder_only_required': False,
        'pre_launch_config': [], 'prepare': None,
        'environment': clean_env(start.get('env')),
        'opens': 'launcher', 'exec_patterns': start.get('program') or [],
        'profile': None,
    }


def _native_alternatives(pattern, lin_info):
    """Return a Linux-native alternative for a Windows executable pattern."""
    if not isinstance(pattern, str) or not pattern.lower().endswith('.exe') or not lin_info:
        return []
    candidate = pattern[:-4]
    return [candidate] if candidate in (lin_info.get('executables') or []) else []


def _profile_allowed_for_os(profile, os_name, lin_info=None):
    systems = profile.get('system') if isinstance(profile, dict) else None
    if isinstance(systems, dict) and systems:
        known = {'windows', 'linux', 'macos'}
        if known.intersection(systems.keys()) and os_name not in systems:
            return False
    if os_name != 'linux':
        return True
    start = profile.get('start') or {}
    programs = start.get('program') or []
    if isinstance(programs, str):
        programs = [programs]
    if not programs:
        return True
    for pattern in programs:
        low = str(pattern).lower()
        if not low.endswith(('.exe', '.cmd', '.bat', '.ps1')):
            return True
        if _native_alternatives(str(pattern), lin_info):
            return True
    return False


def _adapt_plan_for_os(plan, os_name, lin_info=None):
    if os_name != 'linux':
        return plan
    adapted = []
    for pattern in plan.get('exec_patterns') or []:
        native = _native_alternatives(pattern, lin_info)
        if native:
            adapted.extend(native)
        elif not str(pattern).lower().endswith(('.exe', '.cmd', '.bat')):
            adapted.append(pattern)
    plan['exec_patterns'] = list(dict.fromkeys(adapted))
    prepare = plan.get('prepare')
    if prepare:
        programs = []
        for pattern in prepare.get('programs') or []:
            native = _native_alternatives(pattern, lin_info)
            if native:
                programs.extend(native)
            elif not str(pattern).lower().endswith(('.exe', '.cmd', '.bat')):
                programs.append(pattern)
        prepare['programs'] = list(dict.fromkeys(programs))
    return plan


def compute_setup_tier(plan, exec_cands):
    if plan['rom_req_count'] == 0 or len(plan['rom_delivery']) < plan['rom_req_count']:
        return 'guided'
    if plan['requires_extra_files'] or plan['folder_only_required'] or not exec_cands:
        return 'guided'
    req_inps = [i for i in plan['inputs'] if not i.get('optional') and i['role'] not in ROM_EXTRA_ROLES]
    levels = {i['match_level'] for i in req_inps}
    if levels <= {'sha1', 'sha256'}:
        return 'auto_hash'
    if levels <= {'sha1', 'sha256', 'crc32', 'id'}:
        return 'auto_verified'
    return 'auto_confirm'


def plan_score(tier, plan, exec_source):
    t_rank = {'auto_hash': 40, 'auto_verified': 30, 'auto_confirm': 20, 'guided': 0}[tier]
    # prefer absolute-path delivery (template/flag/config/env/positional) over copy over prepare_input
    via_ranks = {'template': 5, 'flag': 5, 'env': 5, 'config': 4, 'positional': 4, 'copy': 3, 'prepare_input': 1}
    d_score = sum(via_ranks.get(d['via'], 0) for d in plan['rom_delivery'])
    exec_score = {'elf_verified_zip': 10, 'elf_verified_tar': 10, 'zip_verified': 8, 'appimage_apprun': 8, 'manifest_patterns': 3}.get(exec_source, 0)
    rel_score = 6 if plan['release_matched'] else 0
    # prefer release embedded manifest slightly over generic Q setup when tiers tie? d_score+exec+rel handles
    return t_rank * 100 + d_score * 10 + exec_score * 5 + rel_score


def strip_internal_inputs(inputs):
    out = []
    for i in inputs:
        out.append({k: v for k, v in i.items() if not k.startswith('_')})
    return out


def _make_profile_plan_for_os(profile, q_hash_inputs, source_label, release_matched, os_name, lin_info, repo_hint=''):
    direct_source = bool(repo_hint and repo_hint.lower() in direct_releases)
    if direct_source and not _profile_allowed_for_os(profile, os_name, lin_info):
        return None
    if direct_source and _prepare_uses_script(profile):
        plan = build_native_gui_plan(profile, source_label)
    else:
        plan = build_profile_plan(profile, q_hash_inputs, source_label, release_matched, include_env_delivery=direct_source)
    return _adapt_plan_for_os(plan, os_name, lin_info) if direct_source else plan


def make_desktop_builds(os_name, asset_list, rl_a, q, rl_prof, prof_source_label, q_hash_inputs, q_pe, name_hint, repo_hint):
    # Group candidate assets by arch, pick best per arch
    by_arch = {}
    for a in asset_list:
        arch = a['arch']
        # Prefer assets with exact OS filename tags (zip with OS in name etc.) and canonical versions
        cur = by_arch.get(arch)
        pin_score = 25 if a['pin_source'] == 'github_release_digest' else (20 if a['pin_source'] == 'recomp_launcher_vt' else 15)
        score = pin_score + (5 if a.get('os_exact', True) else 0) + int(a.get('_scan_rank', 0))
        # Prefer an archive whose executable and embedded profile were actually
        # inspected over a same-release uninspected alternative.
        if cur is None or score > cur[0]:
            by_arch[arch] = (score, a)

    builds = []
    for arch, (_, asset) in by_arch.items():
        u = asset['url']
        zip_entries = None
        single_top = None
        scan_prof = None
        asset_url = u
        if u.lower() in zip_by_low:
            scan_orig_u, scan_obj = zip_by_low[u.lower()]
            zip_entries = scan_obj['entries']
            single_top = scan_obj.get('single_top')
            scan_prof = scan_obj.get('recomplauncher_json')
            asset_url = scan_orig_u
        archive_obj = archive_scans.get(u.lower())
        if isinstance(archive_obj, dict):
            if u.lower().endswith('.zip'):
                zip_entries = archive_obj.get('entries') or []
            single_top = archive_obj.get('single_top')
            if isinstance(archive_obj.get('recomplauncher_json'), dict):
                scan_prof = archive_obj['recomplauncher_json']

        is_appimg = asset['name'].lower().endswith('.appimage')
        install_fmt = 'appimage' if is_appimg else 'archive'
        lin_info = lin_scan.get(asset_url.lower()) if os_name == 'linux' else None
        if os_name == 'linux' and isinstance(archive_obj, dict) and archive_obj.get('executables'):
            lin_info = archive_obj
        nest_info = nested_scan.get(asset_url.lower()) if asset_url.lower().endswith('.zip') else None

        # Candidate plans in evaluation pool
        plans = []
        # Plan 1: archive-embedded recomplauncher.json (exact release, always!)
        if scan_prof and isinstance(scan_prof, dict):
            embedded_plan = _make_profile_plan_for_os(scan_prof, q_hash_inputs, 'embedded_release_manifest', True, os_name, lin_info, repo_hint)
            if embedded_plan:
                plans.append(embedded_plan)
        # Plan 2: RL profile (launcher from release when tag matches, or ours when tag matches)
        if rl_prof and isinstance(rl_prof.get('prof'), dict):
            rl_plan = _make_profile_plan_for_os(rl_prof['prof'], q_hash_inputs, rl_prof['source_label'], rl_prof['release_matched'], os_name, lin_info, repo_hint)
            if rl_plan:
                plans.append(rl_plan)
        # Plan 3: Quiver cached /setup-file profile ONLY if its release version matches asset.release_tag
        if q and q.get('profile') and q['profile'].get('start') and asset.get('release_tag') == q['rel'].get('version'):
            quiver_plan = _make_profile_plan_for_os(q['profile'], q_hash_inputs, 'quiver_cached_profile_same_tag', True, os_name, lin_info, repo_hint)
            if quiver_plan:
                plans.append(quiver_plan)
        # Plan 4: Quiver setupFiles self-contained plan (add exec patterns via Q preferredExecutables)
        if q and (q['l'].get('setupFiles')):
            qp = build_quiver_plan(q['l'])
            plans.append(qp)

        best = None
        best_tuple = None
        for pl in plans:
            pats = list(pl['exec_patterns']) + list(q_pe.get(os_name) or [])
            # Deduplicate preserving order
            seen_p = set()
            pats = [p for p in pats if not (p in seen_p or seen_p.add(p))]
            exec_cands, exec_source = find_executables_for_build(os_name, install_fmt, pats, name_hint, repo_hint, zip_entries, lin_info, nest_info)
            tier = compute_setup_tier(pl, exec_cands)
            sc = plan_score(tier, pl, exec_source)
            if best is None or sc > best_tuple:
                best = (pl, exec_cands, exec_source, tier)
                best_tuple = sc

        if best is None:
            # No plan inputs at all -> pure guided launch with discovered executables
            pats = list(q_pe.get(os_name) or [])
            exec_cands, exec_source = find_executables_for_build(os_name, install_fmt, pats, name_hint, repo_hint, zip_entries, lin_info, nest_info)
            if not exec_cands:
                continue
            best = ({
                'inputs': [], 'args': [], 'rom_delivery': [], 'pre_launch_config': [], 'prepare': None,
                'environment': {}, 'opens': None, 'source': 'none', 'release_matched': False, 'requires_prepare': False,
            }, exec_cands, exec_source, 'guided')

        pl, exec_cands, exec_source, tier = best
        if not exec_cands:
            # never emit a build with no launchable executable
            continue

        # Build native Kyodai install steps metadata for direct use
        primary_exec = exec_cands[0]
        verified_present = set()
        if os_name == 'linux' and lin_info and lin_info.get('executables'):
            verified_present.update(lin_info['executables'])
        if nest_info and nest_info.get('executables'):
            verified_present.update(nest_info['executables'])
        if zip_entries is not None:
            verified_present.update(e['path'] for e in zip_entries if e.get('path'))

        anchor_ok = (primary_exec in verified_present) and not any(ch in primary_exec for ch in ('*', '?'))
        strip_top = True if (not is_appimg and anchor_ok) else False
        extract_step = {
            'action_type': 'appimage_extract' if is_appimg else 'extract',
            'strip_top_directory': strip_top,
        }
        if not is_appimg and anchor_ok:
            extract_step['payload_anchor'] = primary_exec
        else:
            extract_step['payload_anchor'] = None

        chmod_files = []
        if os_name == 'linux' and not is_appimg and verified_present:
            # chmod ONLY exact verified files present in archive (kyodai chmod fails step if any listed file is missing)
            chmod_files = [c for c in exec_cands if c in verified_present][:10]

        # Which inputs are referenced in args as {input:...}?
        tmpl_ids = {d['input_id'] for d in pl['rom_delivery'] if d['via'] == 'template'}
        # Sanity: strip any {input:...} in args that belongs to a NON-optional input not template-delivered
        non_tmpl_req_ids = {i['id'] for i in pl['inputs'] if not i.get('optional')} - tmpl_ids
        clean_args = []
        skip_next = False
        for a in pl['args']:
            has_bad = any('{input:' + rid + '}' in a for rid in non_tmpl_req_ids)
            if has_bad:
                continue  # shouldn't happen given rom_delivery coverage, but safe guard
            clean_args.append(a)

        # requires_prepare: prepare consumes inputs not in start.args OR has done artifacts to build
        prep = pl['prepare']
        prep_req = False
        if prep:
            for a in prep['args']:
                for iid in re.findall(r'\{input:([^}]+)\}', a):
                    if not any(('{input:' + iid + '}') in x for x in clean_args):
                        # input needed by prepare
                        prep_req = True
            if pl['rom_delivery'] and any(d['via'] == 'prepare_input' for d in pl['rom_delivery']):
                prep_req = True

        asset_out = {k: v for k, v in asset.items() if k not in ('os_exact', '_scan_rank')}
        asset_out['url'] = asset_url
        nested_fields = {}
        install_payload = {
            'format': install_fmt,
            'extract': 'appimage_extract' if is_appimg else 'extract',
            'strip_top_directory': extract_step['strip_top_directory'],
            'payload_anchor': extract_step.get('payload_anchor'),
            'chmod_files': chmod_files,
        }
        if nest_info and nest_info.get('executables') and not is_appimg:
            # Inner archive inside outer zip: verified inner executable paths
            in_execs = list(nest_info['executables'])
            # rank against exec_cands first if already matching
            in_sorted = sorted(in_execs, key=lambda c: (tool_penalty(os.path.basename(c)), c.count('/')))
            exec_cands_final = in_sorted[:8]
            in_anchor = exec_cands_final[0]
            tier = tier  # keep computed tier if coherent; nested affects install layout only
            # Recompute tier: exec_cands_final non-empty guaranteed
            if tier == 'guided' and pl.get('rom_req_count', 0) and len(pl.get('rom_delivery') or []) == pl['rom_req_count'] and not pl.get('requires_extra_files') and not pl.get('folder_only_required'):
                tier = compute_setup_tier(pl, exec_cands_final)
            inner_st = nest_info.get('inner_single_top')
            install_payload = {
                'format': 'zip_nested_archive',
                'extract': 'extract_nested',
                'inner_archive': nest_info['inner_archive'],
                'inner_single_top': inner_st,
                'strip_top_directory': True,
                'payload_anchor': in_anchor,
                'chmod_files': exec_cands_final if os_name == 'linux' else [],
            }
            exec_cands = exec_cands_final
            primary_exec = in_anchor
            exec_source = 'inner_tar_verified'
            nested_fields['inner_archive'] = nest_info['inner_archive']

        b = {
            'os': os_name,
            'arch': arch,
            'release_tag': asset['release_tag'],
            'repo': (asset_url.split('github.com/')[1].split('/releases/')[0] if asset_url.startswith('https://github.com/') else None),
            'inner_appimage_args': ['--appimage-extract-and-run'] if (not is_appimg and exec_cands and exec_cands[0].lower().endswith('.appimage')) else [],
            'asset': asset_out,
            'install': install_payload,
            'executable_candidates': exec_cands,
            'exec_source': exec_source,
            'working_directory': '{exe_dir}',
            'environment': pl['environment'],
            'args': clean_args,
            'inputs': strip_internal_inputs(pl['inputs']),
            'rom_delivery': pl['rom_delivery'],
            'pre_launch_config': pl['pre_launch_config'],
            'prepare': prep,
            'requires_prepare': prep_req,
            'opens': pl['opens'],
            'plan_source': pl['source'],
            'profile_release_matched': pl['release_matched'],
            'setup_tier': tier,
        }
        if single_top:
            b['archive_single_top_dir'] = single_top
        builds.append(b)
    return builds


def args_have_in_list(lst, iid):
    # helper returning non-None if iid in args (used above for membership test readability)
    for x in lst:
        if '{input:' + iid + '}' in x:
            return iid
    return None


# ---------- Assemble Android build ----------

def build_android_build(rl_a, rl_and, q):
    for source in (rl_a, rl_and):
        if source and norm_repo(source.get('repo')) in DEFERRED_ANDROID_REPOS:
            return None
    if q and q.get('repo_key') in DEFERRED_ANDROID_REPOS:
        return None
    cands = []
    # RL desktop files.android
    for base in [rl_a, rl_and]:
        if not base:
            continue
        f = (base.get('files') or {}).get('android')
        repo = repo_orig_case(base.get('repo'))
        atag = base.get('android_tag') or base.get('tag')  # NOTE: for rl_and raw, android_tag is right
        if base is rl_and:
            atag = base.get('android_tag') or base.get('tag')
        abis = base.get('android_abis') or []
        if f and ((not abis) or ('arm64-v8a' in abis)) and vt_ok(f) and is_apk(f.get('name')) and repo and atag:
            score = 120 if base is rl_a else 110
            cands.append((score, {
                'url': gh_url(repo, atag, f['name']), 'name': f['name'], 'sha256': str(f['sha256']).lower(),
                'size': None, 'arch': 'arm64', 'pin_source': 'recomp_launcher_vt', 'release_tag': atag,
                'virustotal': 'green' if f['scan'] == 'green' else 'reviewed_false_positive',
                'android_package': base.get('android_package'), 'abis': abis,
            }))
    # Quiver verified APKs
    if q:
        atag = (rl_and.get('android_tag') if rl_and else None) or (rl_a.get('android_tag') if rl_a else None)
        for a in (q['rel'].get('assets') or []):
            u, fn = a.get('url') or '', a.get('filename') or ''
            if not u.startswith('https://github.com/') or a.get('unverifiedChecksum'):
                continue
            chk = str(a.get('checksum') or '')
            if not chk.startswith('sha256:') or not is_apk(fn):
                continue
            if a.get('os') not in ('android', 'unknown'):
                continue
            low = fn.lower()
            if any(w in low for w in ('debug', 'pdb', 'symbols', 'source')) or ('x86' in low and 'arm' not in low):
                continue
            score = 100 + (15 if atag and q['rel'].get('version') == atag else 0)
            pkg = (rl_and.get('android_package') if rl_and else None) or (rl_a.get('android_package') if rl_a else None)
            abis = (rl_and.get('android_abis') if rl_and else None) or (rl_a.get('android_abis') if rl_a else None) or []
            cands.append((score, {
                'url': u, 'name': fn, 'sha256': chk[7:].lower(), 'size': a.get('size'),
                'arch': 'arm64', 'pin_source': 'quiver_verified', 'release_tag': q['rel'].get('version'),
                'virustotal': 'quiver_verified', 'android_package': pkg, 'abis': abis,
            }))
    if not cands:
        return None
    cands.sort(key=lambda x: -x[0])
    ab = cands[0][1]
    pkg = ab.get('android_package')
    ab.pop('android_package', None)
    ab.pop('abis', None)
    ab.pop('os_exact', None)

    # Matching hints for Kyodai's ROM staging on Android: from RL profile inputs or Q setupFiles hashes
    m_inputs = []
    prof = None
    if rl_a:
        prof = (rl_a.get('launcher') if isinstance(rl_a.get('launcher'), dict) else None)
    if not prof and rl_and:
        prof = (rl_and.get('launcher') if isinstance(rl_and.get('launcher'), dict) else None)
    if prof:
        m_inputs = get_profile_inputs(prof)
        if q and q['l'].get('setupFiles'):
            merge_sha_only(m_inputs, [normalize_q_sf_input(s) for s in q['l']['setupFiles']])
    elif q and q['l'].get('setupFiles'):
        m_inputs = [normalize_q_sf_input(s) for s in q['l']['setupFiles']]

    return {
        'os': 'android',
        'arch': 'arm64',
        'release_tag': ab['release_tag'],
        'package': pkg,
        'asset': ab,
        'install': {'format': 'apk', 'action_type': 'apk_install'},
        'rom_supply_mode': 'stage_and_pick',
        'setup_tier': 'android_stage',
        'match_inputs': strip_internal_inputs(m_inputs),
    }


# ---------- Pattern fallbacks (optional non-pinned upstream patterns) ----------

def unpinned_patterns_for(rl_a, os_names=('windows', 'linux')):
    out = {}
    if not rl_a:
        return out
    assets = rl_a.get('assets') or {}
    repo = norm_repo(rl_a.get('repo'))
    for os_name in os_names:
        pat = assets.get(os_name)
        if isinstance(pat, str) and pat and repo:
            fake = pat.replace('*', 'x').replace('?', 'x')
            if is_portable_desktop(fake):
                out[os_name] = {
                    'repo': repo,
                    'glob': pat,
                    'asset_pattern_regex': '^' + re.escape(pat).replace(r'\*', '.*').replace(r'\?', '.') + '$',
                    'note': 'Unpinned glob; resolve via GitHub Releases API and verify GitHub attested asset digest.',
                }
    return out


# ---------- Main assembly ----------

# Build Quiver pool. Keep rejection accounting here so incomplete authoring
# caches are visible instead of silently disappearing from the manifest.
rejects = Counter()
q_pool = []
for a in q_apps:
    slug = a['slug']
    if not a.get('verified'):
        rejects['q_not_verified'] += 1
        continue
    if slug not in q_details:
        rejects['q_missing_details'] += 1
        continue
    det = q_details[slug]
    rels = q_rels.get(slug) or []
    withdrawn_vers = {w.get('version') for w in (det.get('withdrawn') or []) if isinstance(w, dict)}
    safe_rels = [r for r in rels if r.get('version') not in withdrawn_vers and not r.get('prerelease')]
    if not safe_rels:
        safe_rels = [r for r in rels if r.get('version') not in withdrawn_vers]
    if not safe_rels:
        rejects['q_no_safe_releases'] += 1
        continue
    v_ver = (a.get('verified') or {}).get('version')
    chosen = next((r for r in safe_rels if r.get('version') == v_ver), safe_rels[0])
    proj = det.get('project') or {}
    provider = proj.get('provider') or 'github'
    repo_key = norm_repo(proj.get('repository'), provider)
    if not repo_key:
        rejects['q_missing_repository'] += 1
        continue
    l = a.get('launcher') or {}
    io = chosen.get('installationOverride')
    if isinstance(io, dict):
        l = {**l, **{k: v for k, v in io.items() if v is not None}}
    prof = q_sfs.get(slug)
    q_pool.append({
        'slug': slug, 'app': a, 'det': det, 'rel': chosen, 'l': l,
        'repo_key': repo_key, 'provider': provider,
        'profile': prof if isinstance(prof, dict) else None,
        'game_title': (det.get('game') or {}).get('title') or (a.get('games') or [{}])[0].get('title') or a['name'],
        'consoles': a.get('consoles') or [],
        'game_orig_systems': (det.get('game') or {}).get('originalSystems') or [],
    })

q_by_repo = defaultdict(list)
for q in q_pool:
    q_by_repo[q['repo_key']].append(q)

rl_by_id = {a['id']: a for a in rl_apps}
rl_by_repo = defaultdict(list)
for a in rl_apps:
    rk = norm_repo(a.get('repo'))
    if rk:
        rl_by_repo[rk].append(a)

rl_and_by_id = {}
standalone_and = []
for aa in rl_and_apps:
    if aa['id'] in rl_by_id:
        rl_and_by_id[aa['id']] = aa
    else:
        rk = norm_repo(aa.get('repo'))
        cands = rl_by_repo.get(rk, []) if rk else []
        if len(cands) == 1:
            rl_and_by_id[cands[0]['id']] = aa
        else:
            standalone_and.append(aa)

# Pair desktop RL & Quiver (by repo + title similarity)
pairs = {}
q_used = set()
for a in rl_apps:
    rk = norm_repo(a.get('repo'))
    if rk and rk in q_by_repo and len(q_by_repo[rk]) == 1 and len(rl_by_repo[rk]) == 1:
        pairs[a['id']] = q_by_repo[rk][0]
        q_used.add(q_by_repo[rk][0]['slug'])
for a in rl_apps:
    if a['id'] in pairs:
        continue
    rk = norm_repo(a.get('repo'))
    qs = [q for q in q_by_repo.get(rk, []) if q['slug'] not in q_used]
    if not qs:
        continue
    scored = []
    for q in qs:
        score = max(sim(a.get('game') or a.get('name'), q['game_title']), sim(a.get('name') or '', q['app']['name']) * 0.9)
        if CONSOLE_MAP.get(a.get('origin')) and CONSOLE_MAP.get(a.get('origin')) in [CONSOLE_MAP.get(c) for c in q['consoles']]:
            score += 0.1
        scored.append((score, q))
    scored.sort(key=lambda x: -x[0])
    if scored and scored[0][0] >= 0.72 and (len(scored) == 1 or scored[0][0] - scored[1][0] >= 0.12):
        pairs[a['id']] = scored[0][1]
        q_used.add(scored[0][1]['slug'])


def get_rl_prof_info(rl_a, asset_tag):
    """Pick RL profile info strictly matched to asset release tag when from catalog."""
    if not rl_a:
        return None
    if isinstance(rl_a.get('launcher'), dict) and rl_a.get('launcher_from', 'release') == 'release':
        if not asset_tag or rl_a.get('tag') == asset_tag:
            return {'prof': rl_a['launcher'], 'source_label': 'recomp_launcher_release_manifest', 'release_matched': (rl_a.get('tag') == asset_tag)}
    ours = (rl_a.get('ours') or {})
    if isinstance(ours.get('profile'), dict) and len(ours['profile']) > 1:
        if ours.get('tag') and asset_tag and ours.get('tag') == asset_tag:
            return {'prof': ours['profile'], 'source_label': 'catalog_curated_profile_pinned_tag', 'release_matched': True}
        # allow fallback ours only for guided reference, not auto tiers (mark release_matched False -> lower score)
        return {'prof': ours['profile'], 'source_label': 'catalog_fallback_profile', 'release_matched': False}
    # Some projects embed recomplauncher.json only in their Windows archive.
    # Reuse it for another OS asset of the exact same repository and release tag;
    # _profile_allowed_for_os/_adapt_plan_for_os still require a verified native
    # executable and reject Windows-only system profiles such as OpenSmash.
    repo_key = norm_repo(rl_a.get('repo'))
    if repo_key and repo_key in direct_releases and asset_tag:
        tag_part = urllib.parse.quote(str(asset_tag), safe='').lower()
        needle = 'github.com/' + repo_key + '/releases/download/' + tag_part + '/'
        candidates = [(orig.lower(), obj) for orig, obj in zip_by_low.values()]
        candidates.extend((url.lower(), obj) for url, obj in archive_scans.items())
        for url, obj in candidates:
            profile = obj.get('recomplauncher_json') if isinstance(obj, dict) else None
            if needle in url and isinstance(profile, dict):
                return {'prof': profile, 'source_label': 'embedded_release_manifest_same_tag', 'release_matched': True}
    return None


def assemble_port(rl_a, q, rl_and):
    # Prefer q if rl_a missing
    prof_for_launcher = None
    name_hint = (rl_a.get('name') if rl_a else None) or (q['app']['name'] if q else 'Port')
    repo_hint = (norm_repo(rl_a.get('repo')) if rl_a else None) or ((norm_repo(rl_and.get('repo')) if rl_and else None)) or (q['repo_key'] if q else None)
    if not repo_hint and q:
        repo_hint = q['repo_key']
    repo_plain = repo_hint if repo_hint and not repo_hint.startswith('gitlab:') else None

    # Collect asset candidates per OS across both sources (dedup by arch selection inside make_desktop_builds)
    builds = []
    unpinned = unpinned_patterns_for(rl_a) if rl_a else {}

    for os_name in ('windows', 'linux'):
        ra_list = rl_asset_candidates(rl_a, os_name) if rl_a else []
        qa_list = q_asset_candidates(q, os_name) if q else []
        direct_list = direct_asset_candidates(repo_hint, os_name)
        merged_assets = ra_list + qa_list + direct_list
        if not merged_assets:
            continue
        # Pick RL profile per asset tag inside loop: make_desktop_builds currently takes single rl_prof;
        # group assets by release_tag so each group gets its exact-tag-matched profile!
        ded_assets = {}
        for a in merged_assets:
            key = a['url'].lower()
            scan_rank = int(a.get('_scan_rank', 0))
            if key in ded_assets:
                # Preserve the strongest existing pin but carry over evidence
                # that an identical asset was fully scanned by another source.
                scan_rank = max(int(ded_assets[key].get('_scan_rank', 0)), scan_rank)
                ded_assets[key]['_scan_rank'] = scan_rank
            if key not in ded_assets or a['pin_source'] == 'recomp_launcher_vt':
                a['_scan_rank'] = scan_rank
                ded_assets[key] = a
        by_url = {}
        for a in ded_assets.values():
            by_url.setdefault(a['url'].lower(), []).append(a)
        for ukey, alist in by_url.items():
            tag = alist[0]['release_tag']
            rl_pi = get_rl_prof_info(rl_a, tag)
            q_hash_inps = []
            if q and q['l'].get('setupFiles'):
                q_hash_inps = [normalize_q_sf_input(s) for s in q['l']['setupFiles']]
            b_list = make_desktop_builds(os_name, alist, rl_a, q, rl_pi, 'release', q_hash_inps, (q['l'].get('preferredExecutables') or {} if q else {}), name_hint, repo_plain or repo_hint)
            for b in b_list:
                b['asset_pattern'] = (unpinned.get(os_name) or {}).get('asset_pattern_regex')
                b['asset_glob'] = (unpinned.get(os_name) or {}).get('glob')
                builds.append(b)

    # Deduplicate builds per (os, arch) choosing highest setup_tier & exec confidence & tag freshness
    t_rank = {'auto_hash': 4, 'auto_verified': 3, 'auto_confirm': 2, 'guided': 1, 'android_stage': 1}
    exec_rank = {'inner_tar_verified': 5, 'elf_verified_zip': 4, 'elf_verified_tar': 4, 'zip_verified': 3, 'appimage_apprun': 3, 'manifest_patterns': 2}
    by_key = {}
    for b in builds:
        k = (b['os'], b['arch'])
        score = (t_rank.get(b['setup_tier'], 0), exec_rank.get(b['exec_source'], 0), 1 if b['profile_release_matched'] else 0, 1 if b['asset'].get('pin_source') == 'github_release_digest' else 0)
        if k not in by_key or score > by_key[k][0]:
            by_key[k] = (score, b)
    builds = [v[1] for v in by_key.values()]

    # Android build (from rl_a/rl_and/q)
    ab = build_android_build(rl_a, rl_and, q)
    if ab:
        builds.append(ab)

    if not builds:
        return None, 'no_pinned_builds'

    # Metadata
    l = (q['l'] if q else {}) or {}
    tags = []
    src_meta = rl_a or rl_and or {}
    tags.extend(src_meta.get('tags') or [])
    if q:
        tags.extend(q['app'].get('tags') or [])
    tags = list(dict.fromkeys(tags))

    q_project_name = q['app'].get('projectName') if q and q.get('repo_key', '').lower() in direct_releases else None
    name = (rl_a.get('name') if rl_a else None) or (rl_and.get('name') if rl_and else None) or q_project_name or (q['app']['name'] if q else name_hint)
    title = (rl_a.get('game') if rl_a else None) or (rl_and.get('game') if rl_and else None) or (q['game_title'] if q else name)

    origin = (rl_a or rl_and or {}).get('origin')
    q_consoles = [CONSOLE_MAP.get(c) for c in (q['consoles'] if q else [])]
    q_consoles = [c for c in q_consoles if c]
    if not origin and q:
        for cand in (q['consoles'] + q['game_orig_systems']):
            ck = (cand or '').lower()
            if ck in CONSOLE_MAP and CONSOLE_MAP[ck]:
                origin = ck
                break
    kyodai_platform = CONSOLE_MAP.get(origin or '')
    if kyodai_platform not in KYODAI_SLUGS:
        kyodai_platform = None
    if not kyodai_platform and q_consoles:
        kyodai_platform = q_consoles[0]
    source_console = origin or (q['consoles'][0] if q and q['consoles'] else None)

    all_con = [c for c in ([origin] if origin else []) + (q['consoles'] if q else []) if c]
    if all_con and all(c == 'mobile' for c in all_con) and not kyodai_platform:
        return None, 'mobile_only'

    igdb_id = None
    if src_meta and isinstance(src_meta.get('about'), dict) and src_meta['about'].get('igdb'):
        try:
            igdb_id = int(src_meta['about']['igdb'])
        except Exception:
            pass

    # Top-level reference inputs (informational; authoritative ROM inputs are per desktop build!)
    ref_prof = None
    if rl_a and isinstance(rl_a.get('launcher'), dict):
        ref_prof = rl_a['launcher']
    elif q and q.get('profile'):
        ref_prof = q['profile']
    ref_inputs = get_profile_inputs(ref_prof)
    if q and q['l'].get('setupFiles'):
        qsi = [normalize_q_sf_input(s) for s in q['l']['setupFiles']]
        if ref_inputs:
            merge_sha_only(ref_inputs, qsi)
        else:
            ref_inputs = qsi

    requires_extra_files = any((not i.get('optional')) and i['role'] in ROM_EXTRA_ROLES for i in ref_inputs)
    tiers = {b['setup_tier'] for b in builds if b['os'] != 'android'}
    best_tier = 'android_stage'
    for t in ('auto_hash', 'auto_verified', 'auto_confirm', 'guided'):
        if t in tiers:
            best_tier = t
            break

    art_src = rl_a or rl_and or {}
    cover = art_src.get('cover') or ((q['app'].get('libraryArt') or {}).get('capsule') if q else None) or (q['app'].get('artwork') if q else None)
    hero = art_src.get('hero') or ((q['app'].get('libraryArt') or {}).get('hero') if q else None)
    logo = art_src.get('logo') or ((q['app'].get('libraryArt') or {}).get('logo') if q else None)
    icon = art_src.get('icon') or (q['app'].get('artwork') if q else None)

    use_direct_metrics = bool(q and q.get('repo_key', '').lower() in direct_releases)
    q_repo_stats = (q['det'].get('repoStats') or {}) if use_direct_metrics else {}
    q_launcher_stats = (q['det'].get('launcherStats') or {}) if use_direct_metrics else {}
    stars = art_src.get('stars') or q_repo_stats.get('stars') or 0
    downloads = art_src.get('downloads') or q_repo_stats.get('totalDownloads') or q_repo_stats.get('latestReleaseDownloads') or 0
    players = art_src.get('players') or q_launcher_stats.get('activePlayers30d') or q_launcher_stats.get('totalPlayDays') or 0
    cross_listed = bool((rl_a or rl_and) and q)
    has_dev_manifest = bool((rl_a and isinstance(rl_a.get('launcher'), dict)) or (rl_and and isinstance(rl_and.get('launcher'), dict)))

    # Admission maturity bar (keep out 0-signal repos; allow all auto tiers with good binary pins)
    if best_tier in ('guided', 'android_stage'):
        mature = (
            cross_listed or has_dev_manifest
            or (igdb_id is not None and (stars >= 3 or downloads >= 1000 or players >= 3))
            or stars >= 10 or downloads >= 10000
            or (best_tier == 'android_stage' and bool(ab and ab.get('package')))
        )
        if not mature:
            return None, 'below_maturity_bar'

    src_id = (rl_a.get('id') if rl_a else None) or (rl_and.get('id') if rl_and else None) or (q['slug'] if q else name)
    prefix = 'q_' if (not rl_a and not rl_and and q) else 'p_'
    pid = prefix + re.sub(r'[^a-z0-9]+', '_', str(src_id).lower()).strip('_')

    prov_sources = []
    if rl_a or rl_and:
        prov_sources.append('recomp_launcher')
    if q:
        prov_sources.append('quiver')

    rec = {
        'id': pid,
        'name': name,
        'kind': kind_of(src_meta, tags, name),
        'game_title': title,
        'kyodai_platform': kyodai_platform,
        'source_console': source_console,
        'igdb_id': igdb_id,
        'origin': origin,
        'description': src_meta.get('blurb') or (q['app'].get('description') if q else ''),
        'tags': tags[:20],
        'genre': art_src.get('genre'),
        'artwork': {'cover': cover, 'hero': hero, 'icon': icon, 'logo': logo},
        'group': {
            'game_key': (f'igdb:{igdb_id}' if igdb_id else ((q['app'].get('gameId') if q else None) or art_src.get('title') or art_src.get('id'))),
            'slug_title': art_src.get('title'),
        },
        'links': {
            'repo': (f"https://github.com/{next((b.get('repo') for b in builds if b.get('repo')), repo_plain)}" if repo_plain else (f'https://gitlab.com/{repo_hint[7:]}' if repo_hint and repo_hint.startswith('gitlab:') else None)),
            'recomp_launcher': f'https://recomplauncher.com/game/{src_meta["id"]}' if src_meta.get('id') else None,
            'quiver': f'https://quiverlauncher.com/apps/{q["slug"]}' if q else None,
            'source_repo_field': repo_hint,
        },
        'catalog_refs': {
            'primary': src_meta.get('id'),
            'secondary': q['slug'] if q else None,
        },
        'provenance': {
            'sources': prov_sources,
            'cross_listed': cross_listed,
            'has_developer_manifest': has_dev_manifest,
            'stars': stars,
            'downloads': downloads,
            'players': players,
            'ai_level': (q['app'].get('aiLevel') if q else None),
            'trust_tier': 'high' if cross_listed else 'standard',
        },
        'inputs': strip_internal_inputs(ref_inputs),
        'requires_extra_files': requires_extra_files,
        'unpinned_patterns': unpinned,
        'best_tier': best_tier,
        'builds': sorted(builds, key=lambda b: (b['os'], b['arch'])),
    }
    return rec, None


def kind_of(meta, tags, name):
    t = [str(x).lower() for x in (tags or [])]
    nm = (name or '').lower()
    if any('recomp' in x for x in t) or 'recompil' in nm or 'recomp' in nm:
        return 'recomp'
    if any('source port' in x or 'decomp' in x for x in t) or 'source port' in nm or 'decomp' in nm:
        return 'source_port'
    return 'port'


records = []
matched_and_for_desktop = set()

for a in rl_apps:
    rl_and = rl_and_by_id.get(a['id'])
    # Only attach an Android catalog entry directly to a desktop card when same repo
    same_repo = False
    if rl_and and a:
        r1 = norm_repo(rl_and.get('repo'))
        r2 = norm_repo(a.get('repo'))
        if r1 and r2 and r1 == r2:
            same_repo = True
    use_and = rl_and if same_repo else None
    rec, reason = assemble_port(a, pairs.get(a['id']), use_and)
    if rec:
        records.append(rec)
        if use_and:
            matched_and_for_desktop.add(use_and['id'])
    else:
        rejects[reason or 'other'] += 1

# Standalone Quiver (unpaired with RL desktop): attach Android via same-repo RL Android if any, else build Q-only
for q in q_pool:
    if q['slug'] in q_used:
        continue
    rec, reason = assemble_port(None, q, None)
    if rec:
        records.append(rec)
    else:
        rejects['q_' + str(reason)] += 1

# Standalone Android (from rl_android not already attached to desktop record)
for aa in standalone_and:
    if aa['id'] in matched_and_for_desktop:
        continue
    rec, reason = assemble_port(None, None, aa)  # rl_a None, q None -> build_android_build uses rl_and -> works
    if rec:
        records.append(rec)
    else:
        rejects['and_' + str(reason)] += 1

# Consolidate duplicate IDs and cross-source Android cards of same game
by_id = {}
for r in records:
    rid = r['id']
    if rid not in by_id:
        by_id[rid] = r
    else:
        ex = by_id[rid]
        # add missing (os, arch) builds
        have = {(b['os'], b['arch']) for b in ex['builds']}
        for b in r['builds']:
            if (b['os'], b['arch']) not in have:
                ex['builds'].append(b)
                have.add((b['os'], b['arch']))
records = list(by_id.values())

# Merge Android-only records into desktop records when same repo OR (same igdb_id and high title/name match and android-only)
android_only = [r for r in records if not any(b['os'] in ('windows', 'linux') for b in r['builds'])]
others = [r for r in records if any(b['os'] in ('windows', 'linux') for b in r['builds'])]

merged_away = set()
for ao in android_only:
    ao_repo = ao['links'].get('source_repo_field')
    ao_ab = next((b for b in ao['builds'] if b['os'] == 'android'), None)
    ao_pkg = ao_ab.get('package') if ao_ab else None
    best_t = None
    best_score = 0
    for t in others:
        if any(b['os'] == 'android' for b in t['builds']):
            continue
        score = 0
        t_repo = t['links'].get('source_repo_field')
        t_pkg = next((b.get('package') for b in t['builds'] if b['os'] == 'android'), None)
        if ao_repo and t_repo and ao_repo == t_repo:
            score = 100
        elif ao_pkg and t_pkg and ao_pkg == t_pkg and ao_repo and t_repo and ao_repo == t_repo:
            score = 90
        if score > best_score:
            best_score = score
            best_t = t
    if best_t is not None and best_score >= 100 and ao_ab:
        best_t['builds'].append(ao_ab)
        best_t['builds'].sort(key=lambda b: (b['os'], b['arch']))
        if not best_t.get('igdb_id') and ao.get('igdb_id'):
            best_t['igdb_id'] = ao['igdb_id']
        # merge provenance source
        if 'recomp_launcher' not in best_t['provenance']['sources'] and 'recomp_launcher' in ao['provenance']['sources']:
            best_t['provenance']['sources'].append('recomp_launcher')
        merged_away.add(ao['id'])

records = [r for r in records if r['id'] not in merged_away]

# Final dedupe for pure Android records sharing repo + package
seen_and_key = {}
dedup_final = []
for r in records:
    has_desktop = any(b['os'] in ('windows', 'linux') for b in r['builds'])
    ab = next((b for b in r['builds'] if b['os'] == 'android'), None)
    k = (r['links'].get('source_repo_field'), ab.get('package') or (ab['asset']['url'] if ab else None)) if ab and not has_desktop else None
    if k and k in seen_and_key:
        continue
    if k:
        seen_and_key[k] = True
    dedup_final.append(r)
records = dedup_final

# Disambiguate duplicate display names for UI (append game title or platform when names collide across different games)
name_counts = Counter(r['name'].lower() for r in records)
for r in records:
    if name_counts[r['name'].lower()] > 1:
        tag = r['kyodai_platform'] or r['source_console'] or 'port'
        if tag and str(tag).upper() not in r['name']:
            r['display_name'] = f"{r['name']} ({str(tag).upper()})"
        else:
            r['display_name'] = r['name']
    else:
        r['display_name'] = r['name']

# Final sort
tier_rank = {'auto_hash': 0, 'auto_verified': 1, 'auto_confirm': 2, 'android_stage': 3, 'guided': 4}
for r in records:
    tiers = {b['setup_tier'] for b in r['builds'] if b['os'] != 'android'}
    bt = 'android_stage'
    for t in ('auto_hash', 'auto_verified', 'auto_confirm', 'guided'):
        if t in tiers:
            bt = t
            break
    r['best_tier'] = bt
records.sort(key=lambda r: (tier_rank.get(r['best_tier'], 9), -r['provenance']['cross_listed'], -(r['provenance']['stars'] or 0), r['name'].lower()))

# Keep source-specific adapter names inside this offline builder, but emit a
# neutral runtime schema. Runtime code should depend on execution contracts,
# not on whichever catalogs supplied a build or profile.
EMITTED_PIN_SOURCES = {
    'recomp_launcher_vt': 'primary_catalog_verified',
    'quiver_verified': 'secondary_catalog_verified',
}
EMITTED_PLAN_SOURCES = {
    'recomp_launcher_release_manifest': 'primary_catalog_release_manifest',
    'quiver_cached_profile_same_tag': 'secondary_catalog_cached_profile_same_tag',
    'quiver_setup_files': 'secondary_catalog_setup_files',
}
EMITTED_PROVENANCE_SOURCES = {
    'recomp_launcher': 'primary_catalog',
    'quiver': 'secondary_catalog',
}
EMITTED_VERIFICATION_LABELS = {
    'quiver_verified': 'secondary_catalog_verified',
    'green_in_recomp_launcher': 'green_in_primary_catalog',
}


def neutralize_emitted_record(record):
    links = record.get('links') or {}
    links.pop('recomp_launcher', None)
    links.pop('quiver', None)
    provenance = record.get('provenance') or {}
    provenance['sources'] = [EMITTED_PROVENANCE_SOURCES.get(s, s) for s in (provenance.get('sources') or [])]
    for build in record.get('builds') or []:
        if build.get('plan_source') in EMITTED_PLAN_SOURCES:
            build['plan_source'] = EMITTED_PLAN_SOURCES[build['plan_source']]
        asset = build.get('asset') or {}
        if asset.get('pin_source') in EMITTED_PIN_SOURCES:
            asset['pin_source'] = EMITTED_PIN_SOURCES[asset['pin_source']]
        if asset.get('virustotal') in EMITTED_VERIFICATION_LABELS:
            asset['virustotal'] = EMITTED_VERIFICATION_LABELS[asset['virustotal']]


for record in records:
    neutralize_emitted_record(record)

manifest = {
    'schema_version': 2,
    'name': 'Kyodai Curated-Hybrid Ports Manifest',
    'generated_at': datetime.now(timezone.utc).isoformat(),
    'zip_scans_used': sum(1 for v in zip_scan.values() if 'entries' in v),
    'sources': {
        'primary_catalog_desktop': 'https://recomplauncher.com/pc-catalog.json',
        'primary_catalog_android': 'https://recomplauncher.com/api/pc.php?a=android',
        'secondary_catalog_api': 'https://api.quiverlauncher.com/api/v1',
        'github_stable_release_cache': 'Optional authoring-time cache of official stable GitHub releases with sha256 asset digests (github_release_candidates.json).',
    },
    'policy': {
        'pinned_builds_only_in_builds': True,
        'allowed_download_hosts': ['github.com', 'gitlab.com'],
        'allowed_desktop_formats': ['zip', '7z', 'tar.gz', 'tar.xz', 'tar.zst', 'appimage'],
        'allowed_android_formats': ['apk'],
        'binary_verification': 'Verify SHA-256 of downloaded file against asset.sha256 BEFORE extract/appimage_extract/apk_install. Reject on mismatch. (Note: wire expected_sha256 into download_url path or pass explicitly; stock download_url step omits expected_sha256 argument!)',
        'build_selection_rule': 'Select build where build.os == current OS AND build.arch matches CPU arch (x86_64 on desktop x64, arm64 on ARM64). Read build.setup_tier, build.inputs, build.args and build.rom_delivery together from that SAME build object — never mix across builds or with port.inputs (port.inputs is display reference only).',
        'rom_matching_order': ['sha1', 'sha256', 'crc32+size', 'ids/n64_id/iso9660', 'extension_with_confirmation'],
        'n64_byte_order': 'When port/build expects .z64 and input is .v64/.n64, convert a staged copy to big-endian via magic bytes (80 37 12 40 = big endian, 37 80 40 12 = swap adjacent byte pairs, 40 12 37 80 = reverse each 4-byte word) and pad to multiple of 4. Never mutate original ROM file. Note: librecomp runtimes normalize byte order internally when reading via UI, and verify XXH3_64 internally — SHA-1 equality to the target big-endian dump proves XXH3_64 equality.',
        'archive_extraction_rule': 'Unless rom_delivery.as_given is true or port input explicitly lists zip/7z extensions it reads natively, extract downloaded .zip/.7z ROMs with bundled 7z into staging and select the ROM matching expected extension/hash.',
        'unresolved_input_args_rule': 'When an input has no provisioned value (optional inputs, DLC, keys left unset), omit its {input:<id>} token AND its adjacent flag argument (e.g. ["--dlc={input:dlc}"] -> omit whole token; ["--dlc", "{input:dlc}"] -> omit both tokens).',
        'positional_args_rule': 'Inputs delivered via via=positional are inserted immediately after executable (or after base non-flag args per runner), before flag args. Use single input=positional first.',
        'flag_equals_rule': 'When flag ends with "=" (e.g. "--iso="), emit single token flag+path; otherwise emit [flag, path].',
        'nested_archive_rule': 'When install.format == "zip_nested_archive", the downloaded .zip wraps an inner archive (install.inner_archive, e.g. a .tar.gz). Step 1: extract outer zip. Step 2: locate install.inner_archive inside extracted tree and extract it with bundled 7z (tar.gz requires extracting inner .tar then .tar payload if 7z is called with single format; run 7z twice or pass through tar), stripping install.inner_single_top if set so binaries land relative to port_dir. Delete intermediate inner archive files afterwards. Then apply install.chmod_files (+x on Linux).',
        'inner_appimage_rule': 'When install.inner_appimage_args is non-empty (executable inside a normal archive is a .appimage), run executable with inner_appimage_args (e.g. --appimage-extract-and-run) inserted immediately after {exe} and ensure chmod +x on it; avoids requiring FUSE.',
        'cross_repo_android_rule': 'Android builds from a different GitHub repo than desktop builds are kept as separate port cards (linked via shared igdb_id / group.game_key) so a card never silently installs binaries from a different repository than its page claims.',
        'copy_delivery_rule': 'For via=copy, write file to <base_path>/<path>. If working_directory ({exe_dir}) differs from resolved base_path directory, mirror a copy/hardlink into working_directory too so both exe-relative and CWD-relative ports find it.',
        'install_and_updates': {
            'install_dir': 'Each port installs to <ports_root>/<port.id> (separate from emulators).',
            'extract_anchor': 'install.strip_top_directory=true with install.payload_anchor hoists both flat and single-folder-wrapped archives to port_dir root using kyodai\'s existing extraction layout resolver.',
            'chmod': 'On Linux non-AppImage builds, apply install.chmod_files with mode "+x" (chmod files list contains exact verified paths present in archive).',
            'preserve_across_updates': ['port_data', 'port_config', 'port_localdata', 'portable.txt', 'mods', 'recompdata'],
            'local_backup_before_update': 'Back up saves (files matching common save extensions or build pre_launch_config files) into user://backups/ports/<port_id>/ before update/uninstall.',
        },
        'prepare_safety_rule': 'Only run prepare programs resolved inside the verified port install dir; never execute external scripts or interpreters (builder already excludes cmd/sh/bash/python). Run prepare when requires_prepare and prepare.done markers are absent (or release_tag changed); skip when all prepare.done paths exist and start args do not require ROM re-import. Strip RECOMPLAUNCHER_*/PATH/LD_PRELOAD overrides from manifest env; launcher sets RECOMPLAUNCHER=1 and RECOMPLAUNCHER_DATA={port_data}.',
        'android_rom_handoff_rule': 'Android builds have rom_supply_mode=stage_and_pick. Kyodai matches ROM using build.match_inputs (sha1/crc32/extensions) or port.igdb_id + kyodai_platform + extensions on RomM, downloads/extracts/verifies it to shared storage (e.g. <games_root_folder>/.port_roms/<port_id>/), installs APK via apk_install, launches package, and tells user to pick the staged file once in Android\'s picker (unless APK supports documented path extras).',
        'placeholders': {
            '{exe}': 'Resolved executable absolute path',
            '{exe_dir}': 'Directory containing resolved executable (working_directory default)',
            '{port_dir}': 'Port installation root folder (<ports_root>/<port.id>)',
            '{port_data}': '<port_dir>/port_data',
            '{port_config}': '<port_dir>/port_config',
            '{port_localdata}': '<port_dir>/port_localdata',
            '{input:<id>}': 'Absolute path of provisioned ROM/disc for input id <id>',
        },
    },
    'stats': {},
    'ports': records,
}

tier_counts = Counter(r['best_tier'] for r in records)
build_tier_counts = Counter(b['setup_tier'] for r in records for b in r['builds'])
os_arch_counts = Counter(f"{b['os']}/{b['arch']}" for r in records for b in r['builds'])
exec_source_counts = Counter(b.get('exec_source') for r in records for b in r['builds'] if b['os'] != 'android')
pin_source_counts = Counter(b['asset']['pin_source'] for r in records for b in r['builds'])
kind_counts = Counter(r['kind'] for r in records)
plat_counts = Counter(r['kyodai_platform'] or ('src:' + str(r['source_console'])) for r in records)
igdb_count = sum(1 for r in records if r['igdb_id'])

stats = {
    'total_ports': len(records),
    'ports_by_best_tier': dict(tier_counts),
    'builds_by_tier': dict(build_tier_counts),
    'builds_by_os_arch': dict(os_arch_counts),
    'desktop_exec_source_counts': dict(exec_source_counts),
    'builds_by_pin_source': dict(pin_source_counts),
    'ports_by_kind': dict(kind_counts),
    'ports_with_igdb_id': igdb_count,
    'ports_by_kyodai_platform': dict(sorted(plat_counts.items(), key=lambda kv: -kv[1])),
    'rejections': dict(rejects),
}
manifest['stats'] = stats

out_json = f"{OUT_DIR}/kyodai_ports_manifest.json"
with open(out_json, 'w') as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)

print(json.dumps(stats, indent=2))
print("Wrote:", out_json, "bytes:", os.path.getsize(out_json))

# Integrity checks
bad = []
for r in records:
    for b in r['builds']:
        a = b['asset']
        if not a.get('url') or not (a['url'].startswith('https://github.com/') or a['url'].startswith('https://gitlab.com/')):
            bad.append(('url', r['id'], a.get('url')))
        s = a.get('sha256') or ''
        if len(s) != 64 or not re.match(r'^[0-9a-f]{64}$', s):
            bad.append(('sha', r['id']))
        if b['os'] != 'android' and not b.get('executable_candidates'):
            bad.append(('no_exec', r['id'], b['os']))
        if b['os'] != 'android' and b['setup_tier'].startswith('auto'):
            tids = {d['input_id'] for d in b['rom_delivery']}
            for i in b['inputs']:
                if not i.get('optional') and i['role'] not in ROM_EXTRA_ROLES and i['id'] not in tids:
                    bad.append(('undelivered_req_input', r['id'], i['id']))
print("Integrity issues:", len(bad), bad[:10])
assert not bad

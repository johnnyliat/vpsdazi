#!/usr/bin/env python3
"""Independent offline regression checks; never run a real system-mutating command.
Uses Python standard library only, as a developer test dependency.
"""
import hashlib, os, pathlib, re, shutil, subprocess, tempfile, unicodedata
ROOT = pathlib.Path(__file__).resolve().parents[1]
PASS = FAIL = 0

def check(name, condition):
    global PASS, FAIL
    if condition: PASS += 1; print('PASS', name, flush=True)
    else: FAIL += 1; print('FAIL', name, flush=True)

def run(*args, data='', extra=None, cwd=ROOT):
    env = os.environ.copy()
    for k in list(env):
        if k.startswith('VPSDAZI_') or k in ('CATALOG_FILE','LOCKS_FILE','NO_COLOR','COLUMNS'): env.pop(k)
    env.update(TERM='dumb', NO_COLOR='1', LC_ALL='C.UTF-8')
    if extra: env.update(extra)
    return subprocess.run(args, input=data, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, cwd=cwd, env=env, timeout=60)

def width(s):
    return sum(0 if unicodedata.combining(c) or unicodedata.category(c).startswith('C') else 2 if unicodedata.east_asian_width(c) in ('W','F') else 1 for c in s)

with tempfile.TemporaryDirectory(prefix='vpsdazi-v201-') as temp:
    t=pathlib.Path(temp)
    fixture=ROOT/'tests/fixtures/debian13-new'
    env={'VPSDAZI_TEST_MODE':'1','VPSDAZI_FIXTURE_DIR':str(fixture),'VPSDAZI_STATE_DIR':str(t/'state')}
    for path in [ROOT/'bin/vpsdazi',ROOT/'install.sh',*ROOT.glob('core/*.sh'),*ROOT.glob('scripts/*.sh'),*ROOT.glob('tests/*.sh')]:
        check('Bash syntax '+str(path.relative_to(ROOT)),run('bash','-n',str(path)).returncode==0)
    rows=[l.split('\t') for l in (ROOT/'catalog/tools.tsv').read_text().splitlines() if l and not l.startswith('#')]
    check('42 catalogue rows / unique IDs / 22 fields',len(rows)==42 and len({r[0] for r in rows})==42 and all(len(r)==22 and all(r) for r in rows))
    check('version 2.0.1',run('bash','bin/vpsdazi','--version').stdout.strip()=='vpsdazi 2.0.1')
    for w in (40,60,80):
        for mode, cmd, data in [('home',[], '0\n'),('toolbox',['toolbox'],''),('plan',['check','--plan'],'')]:
            result=run('bash','bin/vpsdazi',*cmd,data=data,extra={**env,'COLUMNS':str(w)})
            s=result.stdout
            over=[l for l in s.splitlines() if width(l)>w]
            check(f'{mode} {w} columns / no ANSI / exit 0',result.returncode==0 and not over and '\x1b' not in s)
            if over: print('  overflowing:', over)
            if mode=='home': check(f'home {w} two entries',all(x in s for x in ['[1] 新机一条龙优化','[2] 常用 VPS 工具箱','[0] 退出']) and not re.search(r'\[(3|4|h)\]',s))
            if mode=='toolbox': check(f'toolbox {w} stable slots',all(f'[{i}]' in s for i in range(1,19)))
    result=run('bash','bin/vpsdazi',data='2\n01\n0\n0\n',extra=env)
    check('numeric input 01 accepted / gate and return',result.returncode==0 and '待验收' in result.stdout)
    result=run('bash','bin/vpsdazi','check',extra=env)
    check('non-PTY wizard refuses write',result.returncode!=0 and '没有交互终端' in result.stdout)
    for id in ('tcpquality','nodequality','tcpfit','warp','unlock-media','netquality','hardwarequality','ssh-key','fail2ban'):
        result=run('bash','bin/vpsdazi','run',id,extra=env)
        check('held tool '+id,result.returncode==2 and '尚未完成安全验收' in result.stdout)
    check('catalogue gate statuses',all(r[15]=='reviewed-closed' for r in rows if r[0] in ('tcpquality','nodequality','tcpfit','warp','unlock-media','netquality','hardwarequality','ssh-key','fail2ban')))
    for id in ('dd-reinstall','kernel-change'):
        check('danger excluded '+id,run('bash','bin/vpsdazi','run',id,extra=env).returncode==2)
    # Test actual local install into temporary prefix, no test-mode bypass, no network.
    src=t/'source'; shutil.copytree(ROOT,src,ignore=shutil.ignore_patterns('.git','__pycache__'))
    instenv={'VPSDAZI_INSTALL_PREFIX':str(t/'prefix')}
    result=run('bash','install.sh','--local','--no-run',cwd=src,extra=instenv)
    check('local install',result.returncode==0)
    print(result.stdout,end='')
    binary=t/'prefix/bin/vpsdazi'
    check('installed version',binary.exists() and run('bash',str(binary),'--version').stdout.strip()=='vpsdazi 2.0.1')
    result=run('bash','install.sh','--local','--no-run',cwd=src,extra=instenv)
    check('idempotent same version',result.returncode==0 and '已是当前版本' in result.stdout)
    current=t/'prefix/lib/vpsdazi/current'
    old=os.readlink(current) if current.is_symlink() else None
    p=src/'core/ui.sh'; p.write_text(p.read_text()+'\n# deliberately corrupted\n')
    result=run('bash','install.sh','--local','--no-run',cwd=src,extra=instenv)
    check('tampered source refused, current preserved',result.returncode!=0 and 'sha256' in result.stdout and current.is_symlink() and os.readlink(current)==old)
    result=run('bash','install.sh','--no-run',cwd=ROOT,extra={'VPSDAZI_INSTALL_PREFIX':str(t/'unpinned')})
    check('unpublished remote install fails closed',result.returncode!=0 and '固定提交号尚未填入' in result.stdout and not (t/'unpinned/bin/vpsdazi').exists())
    result=run('bash','bin/vpsdazi','update',extra=env)
    check('floating main update prohibited',result.returncode==2 and '禁止' in result.stdout)
print(f'Focused offline checks: {PASS} passed / {FAIL} failed')
raise SystemExit(bool(FAIL))

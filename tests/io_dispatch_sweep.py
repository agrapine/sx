#!/usr/bin/env python3
# Runs the corpus examples that use `io.Evented` under `io.Dispatch`, and
# compares each output with the snapshot of the example: on macOS, the output
# under `io.Kqueue`.
#
# A copy of each example names `io.Dispatch` in place of `io.Evented`:
# `.{ threadLimit = 0 }` becomes `.{ serial = true }`, so that the fibers run
# one at a time, and any other `threadLimit` becomes `.{}`. An example that
# sets another option of the scheduler core, or reads a field of the core, is
# skipped: `io.Dispatch` has no such option or field. An example that the
# corpus only compiles is skipped.
#
# Usage, from the root of the repository, after building SX:
#   python3 tests/io_dispatch_sweep.py [categories] [name filter]
# The categories default to `concurrency,http`. Exits 1 where an output
# differs, except for the differences of `KNOWN`.
import json, os, re, subprocess, sys, tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
import no_crash_reports

no_crash_reports.disable()

# The examples whose output under `io.Dispatch` differs by design.
KNOWN = {
    # A zero sleep gives the fiber to the end of the GCD queue. The core of
    # `io.Kqueue` holds it until no other fiber of its thread is ready, so
    # the other fiber prints first there.
    'concurrency/a-release-build-switches-fibers-with-no-call-into-the-trace-runtime',
}

repo = os.getcwd()
sx = os.environ.get('SX_BIN') or os.path.join(repo, 'bin', 'sx')
cats = (sys.argv[1] if len(sys.argv) > 1 else 'concurrency,http').split(',')
only = sys.argv[2] if len(sys.argv) > 2 else None
work = tempfile.mkdtemp(prefix='io-dispatch-sweep-')
impl = re.compile(r'io\.(Evented|Kqueue) = \.\{([^}]*)\}')

def dispatchOf(src):
    skip = False
    def one(m):
        nonlocal skip
        fields = [f.strip() for f in m.group(2).split(',') if f.strip()]
        if any(f.split('=')[0].strip() != 'threadLimit' for f in fields):
            skip = True
            return m.group(0)
        if fields and fields[0].split('=')[1].strip() == '0':
            return 'io.Dispatch = .{ serial = true }'
        return 'io.Dispatch = .{}'
    out = impl.sub(one, src)
    if skip or 'evented.' in out:
        return None
    return out

passed, failed, known, skipped = [], [], [], []
for cat in cats:
    d = os.path.join(repo, 'examples', cat)
    for name in sorted(os.listdir(d)):
        if not name.endswith('.sx') or (only and only not in name):
            continue
        base = name[:-3]
        exp = os.path.join(d, 'expected', base)
        if not os.path.exists(exp + '.stdout'):
            continue
        cfg = json.load(open(exp + '.build')) if os.path.exists(exp + '.build') else {}
        src = open(os.path.join(d, name)).read()
        if not impl.search(src):
            continue
        key = cat + '/' + base
        if cfg.get('compile_only') or cfg.get('target'):
            skipped.append(key + ': the corpus only compiles it')
            continue
        new = dispatchOf(src)
        if new is None:
            skipped.append(key + ': it sets an option of the scheduler core')
            continue
        path = os.path.join(work, cat + '__' + name)
        open(path, 'w').write(new)
        try:
            # An example reads files by paths from the root of the repository.
            p = subprocess.run([sx, 'run', path], cwd=repo, capture_output=True, timeout=180)
            got, code, err = p.stdout.decode(errors='replace'), p.returncode, p.stderr.decode(errors='replace')
        except subprocess.TimeoutExpired:
            got, code, err = '', -1, 'timeout'
        want = open(exp + '.stdout').read()
        if want == '\n':
            want = ''
        wantExit = int(open(exp + '.exit').read().strip()) if os.path.exists(exp + '.exit') else 0
        if got == want and code == wantExit:
            passed.append(key)
        elif "on type 'Dispatch'" in err:
            skipped.append(key + ': it reads a field of the scheduler core')
        elif key in KNOWN:
            known.append(key)
        else:
            failed.append((key, code, wantExit, got, want, err))

for k in passed:
    print('ok     ', k)
for k in known:
    print('known  ', k)
for k in skipped:
    print('skip   ', k)
for k, code, wantExit, got, want, err in failed:
    print('FAIL   ', k, 'exit', code, 'snapshot exit', wantExit)
    print('--- output\n' + got + '--- snapshot\n' + want + '--- stderr\n' + err[-2000:])
print(f'{len(passed)} same, {len(known)} known differences, {len(failed)} differ, {len(skipped)} skipped')
sys.exit(1 if failed else 0)

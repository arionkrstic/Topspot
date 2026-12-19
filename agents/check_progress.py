"""Check the index locally or each non-merge commit in BASE..TIP in CI."""
import re
import subprocess
import sys

LOG = 'agents/WORKLOG.md'
KEY = r'(\d{4}-\d{2}-\d{2} · [A-Z]\d+(?:\.\d+)?)'


def git(*args):
    return subprocess.check_output(['git', *args], text=True)


def verify(old, new):
    def require(ok, message):
        if not ok:
            sys.exit(f'{new or "index"}: {message}')

    diff = [old, new] if new else ['--cached']
    subprocess.run(['git', 'diff', '--check', *diff], check=True)
    paths = git('diff', '--name-only', '--diff-filter=AM', *diff, '--').splitlines()
    for path in ('README.md', 'agents/BOARD.md', LOG):
        require(path in paths, 'Missing progress update: ' + path)
    progress = git('diff', '--no-color', '-U0', *diff, '--', 'README.md')
    keys = set(re.findall(r'^\+- ' + KEY + r' — \S', progress, re.M))
    require(keys, 'Add a dated README Progress line')
    before = git('show', old + ':' + LOG) if git('ls-tree', old, '--', LOG) else ''
    after = git('show', new + ':' + LOG)
    require(after.startswith(before), 'Append to the work log; never edit prior records')
    extra = after[len(before):]
    entries = re.split(r'^## ', extra, flags=re.M)
    require(len(entries) > 1 and (not before or not entries[0].strip()), 'Append a work log heading')
    logged = set()
    for entry in entries[1:]:
        heading = re.match(KEY + r' · \S[^\n]*? · \S+ · (active|blocked|done|paused)\n', entry)
        require(heading, 'Use the work log heading format in AGENTS.md')
        logged.add(heading.group(1))
        for field in ('Work', 'Evidence', 'Blockers', 'Next'):
            require(re.search(r'^- ' + field + r': \S', entry, re.M), 'Missing field: ' + field)
    require(keys == logged, 'Match work log and README dates and milestone IDs')


if len(sys.argv) == 1:
    verify('HEAD', '')
elif len(sys.argv) == 3:
    base, tip = sys.argv[1:]
    commits = git('rev-list', '--reverse', '--no-merges', base + '..' + tip).splitlines()
    if not commits:
        sys.exit('No work commits to verify')
    for sha in commits:
        verify(sha + '^', sha)
else:
    sys.exit('Expected no arguments or BASE TIP')

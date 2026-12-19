"""Run with python3 agents/test_progress.py. Only touches disposable Git fixtures."""
from pathlib import Path
import os, subprocess, tempfile

hook = Path(__file__).resolve().parents[1] / '.githooks/pre-commit'
env = {k:v for k,v in os.environ.items() if not k.startswith('GIT_')}
with tempfile.TemporaryDirectory() as folder:
    def git(*args):
        return subprocess.check_output(['git', *args], cwd=folder, env=env, text=True).strip()
    def stage(path, text):
        p = Path(folder, path)
        p.parent.mkdir(exist_ok=True)
        p.write_text(text)
        git('add', path)
    def check(name, good, *args):
        result = subprocess.run(['sh', str(hook), *args], cwd=folder, env=env, capture_output=True, text=True)
        assert (result.returncode == 0) == good, (name, result.stderr, result.stdout)
        print('pass:',name)
    git('init','-q'); git('config','user.name','Fixture'); git('config','user.email','test@example.invalid')
    git('config','core.hooksPath','/dev/null'); git('config','commit.gpgsign','false')
    log = 'agents/WORKLOG.md'
    stage(log,'# Log\n');git('commit','-qm','base');base=git('rev-parse','HEAD')
    stage('README.md','- 2026-12-18 · B1 — Fixture check\n');stage('agents/BOARD.md','Testing\n')
    check('missing record',False)
    record = '## 2026-12-18 · B1 · test · topic · active\n- Work: Check BLE denial\n- Evidence: test command failed as expected\n- Blockers: none\n- Next: run positive control\n'
    stage(log,record);check('rewrite',False)
    stage(log,'# Log\n'+record.split('- Next')[0]);check('incomplete',False)
    stage(log,'# Log\n'+record.replace('B1','A1'));check('unrelated ID',False)
    stage(log,'# Log\n'+record);check('valid staged',True)
    git('commit','-qm','logged');check('valid range',True,base,'HEAD')
    stage('other','unlogged\n');git('commit','-qm','unlogged');check('hidden unlogged commit',False,base,'HEAD')

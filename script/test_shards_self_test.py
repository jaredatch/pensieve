"""Shard planning and the real wrapper's selection, admission and self-test contracts."""
from collections import Counter, defaultdict
import fcntl
import importlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
HEAVY_CLASSES = (
    'PensieveTests/SyncBytePreservationTests',
    'PensieveTests/IngestPreflightTests',
    'PensieveTests/ConflictFolderResolutionTests',
    'PensieveTests/SyncConflictResolutionTests',
    'PensieveTests/ConflictResolutionModelTests',
    'PensieveTests/UpstreamHistorySequenceEnumerationTests',
)
DISK_IMAGE_CLASSES = (
    'PensieveTests/SyncBytePreservationTests',
    'PensieveTests/SkillInstallServiceTests',
    'PensieveTests/ImportFolderTests',
    'PensieveTests/StoreWriteCrashProbeBusyVolumeTests',
    'PensieveTests/FileServiceTests',
    'PensieveTests/ManifestAtomicWriteTests',
)
SWIFT_CLASS_RE = re.compile(
    r'^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*'
    r'(?:(?:public|internal|private|fileprivate|open|final)\s+)*'
    r'class\s+([A-Za-z_][A-Za-z0-9_]*)\b',
    re.MULTILINE,
)
FIXTURE = 'PensieveTests/A/one 9\nPensieveTests/A/two 1\nPensieveTests/B/one 8\nPensieveTests/C/one 6\nPensieveTests/D/one 4\nPensieveTests/E/one 2\nPensieveTests/F/one 2\nPensieveTests/Zero/one 0\n'
TESTS = ['PensieveTests/A/one', 'PensieveTests/A/two', 'PensieveTests/B/one',
         'PensieveTests/C/one', 'PensieveTests/D/one', 'PensieveTests/E/one',
         'PensieveTests/F/one', 'PensieveTests/Zero/one',
         'PensieveTests/New/one', 'PensieveTests/New/two']


class ShardPlanTests(unittest.TestCase):
    def test_complete_balanced_deterministic_class_partition(self):
        planner = importlib.import_module('test_shards')
        for text in (FIXTURE, (SCRIPTS.parent / '.slipway/timings').read_text()):
            weights = defaultdict(float)
            for line in text.splitlines():
                identifier, seconds = line.split()
                weights[identifier.rsplit('/', 1)[0]] += float(seconds)
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'timings'
                for count in (1, 2, 3, 5):
                    path.write_text(text)
                    shares = planner.plan(path, count)
                    self.assertEqual(len(shares), count)
                    self.assertEqual(Counter(c for share in shares for c in share), Counter(weights.keys()))
                    totals = [sum(weights[c] for c in share) for share in shares]
                    self.assertLessEqual(max(totals) - min(totals), max(weights.values()) + 1e-8)
                    lines = text.splitlines()
                    random.Random(185).shuffle(lines)
                    path.write_text('\n'.join(lines) + '\n')
                    self.assertEqual(planner.plan(path, count), shares)

    def test_invalid_timings_are_diagnostics_not_plans(self):
        planner = importlib.import_module('test_shards')
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'timings'
            for text in (None, '', 'garbage\n', 'T/C/t 1 extra\n', 'T//t 1\n', 'T/C/t/extra 1\n',
                         'T/C/t -1\n', 'T/C/t -inf\n', 'T/C/t inf\n', 'T/C/t nan\n', 'T/C/t nope\n',
                         'T/C/t 1\nT/C/t 2\n'):
                with self.subTest(text=text):
                    if text is not None:
                        path.write_text(text)
                    with self.assertRaisesRegex(ValueError, str(path)):
                        planner.plan(path, 3)

    def run_jobs(self, text, count):
        classes = {line.split()[0].rsplit('/', 1)[0] for line in text.splitlines()}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'timings'
            path.write_text(text)
            skipped = {}
            for job in range(1, count + 1):
                result = subprocess.run(
                    [sys.executable, '-B', str(SCRIPTS / 'test_shards.py'), str(path), f'{job}/{count}'],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                lines = result.stdout.splitlines()
                self.assertEqual(len(lines), len(set(lines)))
                skipped[job] = set(lines)
                self.assertTrue(skipped[job].issubset(classes))
        job_for = {}
        for name in classes:
            running = [job for job in range(1, count + 1) if name not in skipped[job]]
            self.assertEqual(len(running), 1, f'{name} ran in jobs {running}')
            job_for[name] = running[0]
        return job_for

    def assert_declared_test_classes(self, identifiers):
        tests_dir = SCRIPTS.parent / 'PensieveTests'
        excluded = tests_dir / 'Fixtures' / 'GitProcessProbe'
        declared = set()
        for swift_file in tests_dir.rglob('*.swift'):
            if excluded in swift_file.parents:
                continue
            declared.update(SWIFT_CLASS_RE.findall(swift_file.read_text()))
        for identifier in identifiers:
            target, class_name = identifier.split('/', 1)
            self.assertEqual(target, 'PensieveTests')
            self.assertIn(class_name, declared, f'{identifier} is not declared as a class under PensieveTests/')

    def test_heavy_classes_are_spread_by_their_seconds_first(self):
        self.assert_declared_test_classes(HEAVY_CLASSES)
        for index, name in enumerate(HEAVY_CLASSES):
            other = HEAVY_CLASSES[(index + 1) % len(HEAVY_CLASSES)]
            text = (
                f'{name}/t 80\n'
                f'{other}/t 70\n'
                'PensieveTests/OrdinaryA/t 100\n'
                'PensieveTests/OrdinaryB/t 90\n'
            )
            with self.subTest(heavy=name):
                jobs = self.run_jobs(text, 3)
                self.assertEqual(jobs[name], 1)
                self.assertEqual(jobs[other], 2)

        lines = [
            f'{HEAVY_CLASSES[0]}/t 90',
            f'{HEAVY_CLASSES[1]}/t 80',
            f'{HEAVY_CLASSES[2]}/t 70',
            f'{HEAVY_CLASSES[3]}/t 60',
            f'{HEAVY_CLASSES[4]}/t 50',
            f'{HEAVY_CLASSES[5]}/t 40',
            'PensieveTests/OrdinaryA/t 200',
            'PensieveTests/OrdinaryB/t 190',
            'PensieveTests/OrdinaryC/t 180',
        ]
        expected_heavy = {
            1: {HEAVY_CLASSES[0], HEAVY_CLASSES[5]},
            2: {HEAVY_CLASSES[1], HEAVY_CLASSES[4]},
            3: {HEAVY_CLASSES[2], HEAVY_CLASSES[3]},
        }
        jobs = self.run_jobs('\n'.join(lines) + '\n', 3)
        by_job = {job: {name for name in HEAVY_CLASSES if jobs[name] == job} for job in (1, 2, 3)}
        self.assertEqual(by_job, expected_heavy)

        shuffled = list(lines)
        random.Random(348).shuffle(shuffled)
        self.assertEqual(self.run_jobs('\n'.join(shuffled) + '\n', 3), jobs)

    def test_disk_image_classes_are_dealt_out_evenly(self):
        self.assert_declared_test_classes(DISK_IMAGE_CLASSES)
        sync_byte = 'PensieveTests/SyncBytePreservationTests'
        disk_only = [name for name in DISK_IMAGE_CLASSES if name != sync_byte]
        for name in DISK_IMAGE_CLASSES:
            other = disk_only[1] if name == disk_only[0] else disk_only[0]
            text = (
                f'{name}/t 5\n'
                f'{other}/t 4\n'
                'PensieveTests/OrdinaryA/t 100\n'
            )
            with self.subTest(disk=name):
                jobs = self.run_jobs(text, 3)
                self.assertEqual(jobs[name], 1)
                self.assertEqual(jobs[other], 2)

        heavy = 'PensieveTests/IngestPreflightTests'
        disk = disk_only[0]
        text = (
            f'{heavy}/t 70\n'
            f'{sync_byte}/t 10\n'
            f'{disk}/t 5\n'
        )
        jobs = self.run_jobs(text, 2)
        self.assertNotEqual(jobs[disk], jobs[sync_byte])
        self.assertEqual(jobs[disk], jobs[heavy])

    def test_even_jobs_win_over_dealing_out_disk_image_classes(self):
        heavy = 'PensieveTests/IngestPreflightTests'
        sync_byte = 'PensieveTests/SyncBytePreservationTests'
        disk = 'PensieveTests/FileServiceTests'

        even_text = f'{heavy}/t 10\n{sync_byte}/t 1\n{disk}/t 1\n'
        even_jobs = self.run_jobs(even_text, 2)
        self.assertEqual(even_jobs[disk], even_jobs[heavy])
        self.assertNotEqual(even_jobs[disk], even_jobs[sync_byte])

        skewed_weights = {heavy: 10.0, sync_byte: 1.0, disk: 10.0}
        skewed_text = f'{heavy}/t 10\n{sync_byte}/t 1\n{disk}/t 10\n'
        skewed_jobs = self.run_jobs(skewed_text, 2)
        self.assertEqual(skewed_jobs[disk], skewed_jobs[sync_byte])
        self.assertNotEqual(skewed_jobs[disk], skewed_jobs[heavy])
        totals = [
            sum(weight for name, weight in skewed_weights.items() if skewed_jobs[name] == job)
            for job in (1, 2)
        ]
        self.assertLessEqual(max(totals) - min(totals), 10.0)


class WrapperFixture(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='pensieve-shards-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        scripts = self.root / 'script'
        scripts.mkdir()
        for name in ('test.sh', 'test_shards.py', 'test_runs.py', 'test_diagnostics.py', 'test_temp_cleanup.py'):
            if (SCRIPTS / name).exists():
                shutil.copy2(SCRIPTS / name, scripts / name)
        for name in ('generate.sh', 'check-live-defaults.py', 'check-path-syntax.py'):
            if name.endswith('.sh'):
                code = '#!/bin/sh\nprintf "generate\\n" >> "$FIXTURE_CALLS"\n'
            else:
                code = ('import os\nfrom pathlib import Path\n'
                        f'with Path(os.environ["FIXTURE_CALLS"]).open("a") as calls: calls.write({name!r} + "\\n")\n')
            (scripts / name).write_text(code)
            (scripts / name).chmod(0o755)
        (self.root / '.slipway').mkdir()
        self.timings = self.root / '.slipway/timings'
        self.timings.write_text(FIXTURE)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.record = self.root / 'selected.json'
        self.history = self.root / 'history.jsonl'
        self.calls = self.root / 'calls'
        # Stub xcodebuild and xcrun shapes follow Actions run 47583545327's
        # failed-test-evidence-3 artifact (FailedRuns/20261206T000822Z-1456.xcresult).
        self.stub('xcodebuild', '''import fcntl, json, os, pathlib, sys
args = sys.argv[1:]
tests = json.loads(os.environ['FIXTURE_TESTS'])
def matches(test, identifier):
    return test == identifier or test.startswith(identifier + '/')
only, skip = [], []
for i, arg in enumerate(args):
    if arg in ('-only-testing', '-skip-testing'):
        (only if arg == '-only-testing' else skip).append(args[i + 1])
    elif arg.startswith(('-only-testing:', '-skip-testing:')):
        (only if arg.startswith('-only-testing:') else skip).append(arg.split(':', 1)[1])
selected = [test for test in tests if (not only or any(matches(test, item) for item in only))
            and not any(matches(test, item) for item in skip)]
history_path = pathlib.Path(os.environ['FIXTURE_HISTORY'])
call_index = len(history_path.read_text().splitlines()) if history_path.exists() else 0
plan_path = os.environ.get('FIXTURE_PLAN')
spec = {}
if plan_path:
    steps = json.loads(pathlib.Path(plan_path).read_text())
    if call_index < len(steps):
        spec = steps[call_index]
bundle = pathlib.Path(args[args.index('-resultBundlePath') + 1])
bundle_existed_before = bundle.exists()
run_dir = bundle.parent
temp_root = os.environ.get('TEST_RUNNER_PENSIEVE_TEST_TEMP_ROOT')
temp_root_exists = bool(temp_root and pathlib.Path(temp_root).is_dir())
temp_root_empty = bool(temp_root_exists and not any(pathlib.Path(temp_root).iterdir()))
if temp_root_exists and spec.get('leave_in_temp_root', True):
    (pathlib.Path(temp_root) / f'leftover-{call_index}.tmp').write_text('fixture')
lock_path = run_dir / '.active.lock'
active_lock_held = False
if lock_path.exists():
    with lock_path.open('r+') as lock_file:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(lock_file, fcntl.LOCK_UN)
        except BlockingIOError:
            active_lock_held = True
if 'executed' in spec:
    executed = list(spec['executed'])
elif 'omit_classes' in spec:
    omitted = set(spec['omit_classes'])
    executed = [test for test in selected if test.split('/')[1] not in omitted]
else:
    executed = list(selected)
record = {
    'call': call_index,
    'args': args,
    'tests': selected,
    'executed': executed,
    'bundle': str(bundle),
    'bundle_existed_before': bundle_existed_before,
    'run_dir': str(run_dir),
    'temp_root': temp_root,
    'temp_root_exists': temp_root_exists,
    'temp_root_empty': temp_root_empty,
    'git_ceiling': os.environ.get('TEST_RUNNER_GIT_CEILING_DIRECTORIES'),
    'active_lock_held': active_lock_held,
}
pathlib.Path(os.environ['FIXTURE_RECORD']).write_text(json.dumps(record))
with history_path.open('a') as handle:
    handle.write(json.dumps(record) + '\\n')
if bundle_existed_before:
    print(f'xcodebuild: error: result bundle already exists at {bundle}', file=sys.stderr)
    sys.exit(64)
test_failures = []
if 'fail_tests' in spec:
    for idx, item in enumerate(spec['fail_tests'], 1):
        if isinstance(item, dict):
            test_failures.append(item)
            continue
        parts = item.split('/')
        if len(parts) == 3:
            target, cls, method = parts
        else:
            target, cls, method = 'PensieveTests', parts[0], parts[1]
        base_method = method[:-2] if method.endswith('()') else method
        full_id = f'{target}/{cls}/{base_method}'
        if full_id in executed or spec.get('force_failures'):
            test_failures.append({
                'failureText': 'XCTAssertTrue failed',
                'targetName': target,
                'testIdentifier': idx,
                'testIdentifierString': f'{cls}/{base_method}()',
                'testIdentifierURL': f'test://com.apple.xcode/Pensieve/{target}/{cls}/{base_method}',
                'testName': f'{base_method}()',
            })
elif os.environ.get('FIXTURE_FAIL') in executed:
    target, cls, base_method = os.environ['FIXTURE_FAIL'].split('/')
    test_failures.append({
        'failureText': 'XCTAssertTrue failed',
        'targetName': target,
        'testIdentifier': 1,
        'testIdentifierString': f'{cls}/{base_method}()',
        'testIdentifierURL': f'test://com.apple.xcode/Pensieve/{target}/{cls}/{base_method}',
        'testName': f'{base_method}()',
    })
for extra in spec.get('extra_failures', []):
    test_failures.append(extra)
exit_code = spec['exit'] if 'exit' in spec else (65 if test_failures else 0)
if spec.get('create_bundle', True):
    bundle.mkdir()
    (bundle / 'call-marker').write_text(str(call_index))
    failed_ids = {entry['testIdentifierString'] for entry in test_failures
                  if isinstance(entry, dict) and isinstance(entry.get('testIdentifierString'), str)}
    total_count = spec['total_count'] if 'total_count' in spec else len(executed)
    failed_count = len(failed_ids)
    passed_count = max(0, total_count - failed_count)
    result_str = spec['summary_result'] if 'summary_result' in spec else ('Failed' if (exit_code != 0 or test_failures) else 'Passed')
    summary = {
        'result': result_str,
        'totalTestCount': total_count,
        'passedTests': passed_count,
        'failedTests': failed_count,
        'skippedTests': 0,
        'expectedFailures': 0,
        'testFailures': test_failures,
        'title': 'Test - Pensieve',
    }
    if 'summary_override' in spec:
        override = spec['summary_override']
        if isinstance(override, dict):
            summary.update(override)
            (bundle / 'summary.json').write_text(json.dumps(summary))
        else:
            (bundle / 'summary.json').write_text(str(override))
    else:
        (bundle / 'summary.json').write_text(json.dumps(summary))
    by_class = {}
    for test in executed:
        target, cls, base_method = test.split('/')
        by_class.setdefault(cls, []).append((target, base_method))
    suite_nodes = []
    for cls, methods in by_class.items():
        case_nodes = []
        suite_failed = False
        for target, base_method in methods:
            ident = f'{cls}/{base_method}()'
            case_result = 'Failed' if ident in failed_ids else 'Passed'
            if case_result == 'Failed':
                suite_failed = True
            case_nodes.append({
                'name': f'{base_method}()',
                'nodeIdentifier': ident,
                'nodeIdentifierURL': f'test://com.apple.xcode/Pensieve/{target}/{cls}/{base_method}',
                'nodeType': 'Test Case',
                'result': case_result,
            })
        suite_nodes.append({
            'name': cls,
            'nodeIdentifierURL': f'test://com.apple.xcode/Pensieve/PensieveTests/{cls}',
            'nodeType': 'Test Suite',
            'result': 'Failed' if suite_failed else 'Passed',
            'children': case_nodes,
        })
    tests_payload = {
        'devices': [],
        'testPlanConfigurations': [],
        'testNodes': [{
            'name': 'Pensieve',
            'nodeType': 'Test Plan',
            'result': result_str,
            'children': [{
                'name': 'PensieveTests',
                'nodeIdentifierURL': 'test://com.apple.xcode/Pensieve/PensieveTests',
                'nodeType': 'Unit test bundle',
                'result': result_str,
                'children': suite_nodes,
            }],
        }],
    }
    (bundle / 'tests.json').write_text(json.dumps(tests_payload))
    if 'summary_exit' in spec:
        (bundle / 'summary.exit').write_text(str(spec['summary_exit']))
    if 'tests_exit' in spec:
        (bundle / 'tests.exit').write_text(str(spec['tests_exit']))
sys.exit(exit_code)
''')
        self.stub('xcrun', '''import pathlib, sys
# Mirrors real xcresulttool output and error exits from Actions run 47583545327
# (failed-test-evidence-3, FailedRuns/20261206T000822Z-1456.xcresult).
args = sys.argv[1:]
if len(args) < 5 or args[:3] != ['xcresulttool', 'get', 'test-results'] or args[3] not in ('summary', 'tests'):
    print(f'Error: unexpected xcresulttool arguments: {args}', file=sys.stderr)
    sys.exit(64)
subcommand = args[3]
if '--path' not in args:
    print('Error: missing --path argument', file=sys.stderr)
    sys.exit(64)
path_index = args.index('--path')
if path_index + 1 >= len(args):
    print('Error: missing path value', file=sys.stderr)
    sys.exit(64)
bundle = pathlib.Path(args[path_index + 1])
if not bundle.is_dir():
    print(f'Error: File or directory does not exist at path: {bundle}.', file=sys.stderr)
    sys.exit(64)
exit_file = bundle / f'{subcommand}.exit'
if exit_file.exists():
    print(f'Error: simulated xcresulttool {subcommand} failure', file=sys.stderr)
    sys.exit(int(exit_file.read_text().strip()))
payload = bundle / f'{subcommand}.json'
if not payload.is_file():
    print(f'Error: Failed to create a new result bundle reader at {bundle}', file=sys.stderr)
    sys.exit(64)
print(payload.read_text())
''')
        self.stub('getconf', 'print("/nonexistent-pensieve-fixture")\n')
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'],
                        HOME=str(self.root / 'home'), XP_TEST_LOCK_HELD='1',
                        FIXTURE_TESTS=json.dumps(TESTS), FIXTURE_RECORD=str(self.record),
                        FIXTURE_HISTORY=str(self.history), FIXTURE_CALLS=str(self.calls))
        for key in ('XP_TEST_T0', 'XP_TEST_FULL_HELD', 'TEST_RUNNER_PENSIEVE_TEST_WINDOW_SAMPLE_DIR',
                    'TEST_RUNNER_PENSIEVE_TEST_DIAGNOSTICS_DIR',
                    'PENSIEVE_TEST_RETRY_ALONE', 'GITHUB_STEP_SUMMARY', 'GITHUB_OUTPUT'):
            self.env.pop(key, None)

    def stub(self, name, code):
        path = self.bin / name
        path.write_text('#!/usr/bin/env python3\nimport os, pathlib\n'
                        'with pathlib.Path(os.environ["FIXTURE_CALLS"]).open("a") as calls: calls.write("' + name + '\\n")\n' + code)
        path.chmod(0o755)

    def run_wrapper(self, *args, env=None, timeout=5):
        command = ['/bin/bash', str(self.root / 'script/test.sh'), *args]
        with subprocess.Popen(command, env=env or self.env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, start_new_session=True) as process:
            try:
                stdout, stderr = process.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate()
                self.fail(f'wrapper did not return within {timeout} seconds: {args}')
            return subprocess.CompletedProcess(command, process.returncode, stdout, stderr)


class WrapperShardTests(WrapperFixture):
    def selected(self, *args, failing=None):
        env = dict(self.env, FIXTURE_FAIL=failing or '')
        result = self.run_wrapper(*args, env=env)
        self.assertTrue(self.record.exists(), result.stdout + result.stderr)
        record = json.loads(self.record.read_text())
        self.assertIn(f"PENSIEVE_TEST_COUNT={len(record['tests'])}\n", result.stdout)
        self.assertEqual(result.returncode, 65 if failing in record['tests'] else 0, result.stderr)
        self.assertNotIn('-parallel-testing-worker-count', record['args'])
        self.assertNotIn('-maximum-parallel-testing-workers', record['args'])
        return record

    def test_shares_cover_actual_tests_and_new_classes_without_other_restrictions(self):
        for count in (1, 2, 3):
            occurrences = Counter()
            records = [self.selected('--shard', f'{index}/{count}') for index in range(1, count + 1)]
            class_sets = [{test.rsplit('/', 1)[0] for test in record['tests'] if '/New/' not in test} for record in records]
            for index, record in enumerate(records):
                occurrences.update(record['tests'])
                selection = [arg for arg in record['args'] if arg.startswith(('-only-testing', '-skip-testing'))]
                self.assertTrue(all(arg == '-skip-testing' for arg in selection), record)
                skips = {record['args'][i + 1] for i, arg in enumerate(record['args']) if arg == '-skip-testing'}
                self.assertEqual(skips, set().union(*(classes for j, classes in enumerate(class_sets) if j != index)))
            self.assertEqual(occurrences, Counter({test: count if '/New/' in test else 1 for test in TESTS}))
        full = self.selected()
        self.assertEqual(full['tests'], TESTS)
        self.assertFalse(any(arg.startswith(('-skip-testing', '-only-testing')) for arg in full['args']))
        self.assertEqual(self.selected('--filter', 'A')['tests'], TESTS[:2])

    def test_selected_failure_fails_only_its_share_and_zero_count_is_refused(self):
        failing = TESTS[0]
        runs = [self.selected('--shard', f'{index}/3', failing=failing) for index in (1, 2, 3)]
        self.assertEqual(sum(failing in run['tests'] for run in runs), 1)
        env = dict(self.env, FIXTURE_TESTS='[]')
        for args in (('--shard', '1/3'), ('--filter', 'Missing')):
            result = self.run_wrapper(*args, env=env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('zero tests', result.stderr)

    def test_invalid_options_and_timings_refuse_before_held_locks_or_tools(self):
        directory = Path(self.env['HOME']) / '.local/state/execplan'
        directory.mkdir(parents=True)
        holder = directory / 'test.lock.holder'
        holder.write_bytes(b'fixture holder\n')
        # Real kernel locks held by a separate process (this test), with neither inherited bypass.
        env = dict(self.env)
        env.pop('XP_TEST_LOCK_HELD', None)
        with (directory / 'test.lock').open('w') as lock, (directory / 'test-full.lock').open('w') as full:
            fcntl.flock(lock, fcntl.LOCK_EX)
            fcntl.flock(full, fcntl.LOCK_EX)
            cases = [('--shard',), *[('--shard', value) for value in
                     ('0/3', '4/3', '1/0', '-1/3', 'x', '1/x', '1/3/5')],
                     ('--shard', '1/3', '--filter', 'A'), ('--filter', 'A', '--shard', '1/3'),
                     ('--typo',), ('--self-test', 'extra')]
            for args in cases:
                with self.subTest(args=args):
                    result = self.run_wrapper(*args, env=env)
                    self.assertEqual(result.returncode, 64, result.stderr)
                    self.assertIn('usage:', result.stderr)
            for content in (None, '', 'broken\n'):
                with self.subTest(timings=content):
                    if content is None:
                        self.timings.unlink()
                    else:
                        self.timings.write_text(content)
                    result = self.run_wrapper('--shard', '1/3', env=env)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(str(self.timings), result.stderr)
            self.assertEqual(holder.read_bytes(), b'fixture holder\n')
            self.assertFalse(self.calls.exists())


class SelfTestWiringTests(WrapperFixture):
    def test_shard_self_test_failure_reaches_wrapper(self):
        scripts = self.root / 'script'
        for name in ('test_lifecycle_self_test.py', 'test_display_self_test.py'):
            (scripts / name).write_text('pass\n')
        marker = self.root / 'shards-ran'
        (scripts / 'test_shards_self_test.py').write_text(
            f'from pathlib import Path\nPath({str(marker)!r}).touch()\nraise SystemExit(7)\n')
        result = subprocess.run(['/bin/bash', str(scripts / 'test.sh'), '--self-test'],
                                env=self.env, capture_output=True, text=True, timeout=15)
        self.assertTrue(marker.exists(), result.stdout + result.stderr)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('test.sh --self-test: OK', result.stdout)


class WrapperRetryTests(WrapperFixture):
    def setUp(self):
        super().setUp()
        timings_lines = [
            'PensieveTests/C01/testOne 1',
            'PensieveTests/C01/testTwo 1',
            'PensieveTests/C01/testThree 1',
        ]
        tests = [
            'PensieveTests/C01/testOne',
            'PensieveTests/C01/testTwo',
            'PensieveTests/C01/testThree',
        ]
        for index in range(2, 16):
            cls = f'C{index:02d}'
            timings_lines.append(f'PensieveTests/{cls}/testOne 3')
            tests.append(f'PensieveTests/{cls}/testOne')
        tests.append('PensieveTests/UntimedNew/testNew')
        self.timings.write_text('\n'.join(timings_lines) + '\n')
        self.env['FIXTURE_TESTS'] = json.dumps(tests)
        planner = importlib.import_module('test_shards')
        shares = planner.plan(self.timings, 3)
        self.share1_classes = [name.split('/', 1)[1] for name in shares[0]]
        self.assertEqual(self.share1_classes, ['C01', 'C04', 'C07', 'C10', 'C13'])
        self.failed_runs = self.root / 'DerivedData/FailedRuns'

    def run_plan(self, steps, *args, switch='1', reset_failed_runs=True):
        if not args:
            args = ('--shard', '1/3')
        self.history.unlink(missing_ok=True)
        self.record.unlink(missing_ok=True)
        if reset_failed_runs and self.failed_runs.exists():
            shutil.rmtree(self.failed_runs)
        plan_path = self.root / 'plan.json'
        plan_path.write_text(json.dumps(steps))
        summary = self.root / 'step-summary.md'
        summary.write_text('')
        output = self.root / 'github-output.txt'
        output.write_text('')
        env = dict(self.env, FIXTURE_PLAN=str(plan_path),
                   GITHUB_STEP_SUMMARY=str(summary), GITHUB_OUTPUT=str(output))
        if switch is not None:
            env['PENSIEVE_TEST_RETRY_ALONE'] = switch
        result = self.run_wrapper(*args, env=env, timeout=30)
        history = [json.loads(line) for line in self.history.read_text().splitlines()] if self.history.exists() else []
        return result, history, summary, output

    def kept_bundles(self):
        if not self.failed_runs.exists():
            return []
        return sorted(self.failed_runs.glob('*.xcresult'))

    def kept_markers(self):
        markers = set()
        for bundle in self.kept_bundles():
            marker = bundle / 'call-marker'
            if marker.is_file():
                markers.add(marker.read_text().strip())
        return markers

    def test_a_class_that_passes_alone_turns_the_run_green(self):
        result, history, _, _ = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne']},
            {},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(history), 2, result.stderr)
        first_args, retry_args = history[0]['args'], history[1]['args']
        self.assertIn('-skip-testing', first_args)
        self.assertNotIn('-skip-testing', retry_args)
        only_indices = [i for i, arg in enumerate(retry_args) if arg == '-only-testing']
        self.assertEqual([retry_args[i + 1] for i in only_indices], ['PensieveTests/C01'])
        self.assertEqual(result.stdout.splitlines()[-1], f"PENSIEVE_TEST_COUNT={len(history[0]['tests'])}")
        self.assertEqual(len(self.kept_bundles()), 1)
        self.assertEqual(self.kept_markers(), {'0'})

    def test_every_test_that_flaked_is_named_in_the_log_and_the_job_summary(self):
        result, history, summary, _ = self.run_plan([
            {'fail_tests': [
                'PensieveTests/C01/testOne',
                'PensieveTests/C01/testOne',
                'PensieveTests/C01/testTwo',
                'PensieveTests/C01/testThree',
            ]},
            {},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(history), 2, result.stderr)
        expected = ['C01/testOne()', 'C01/testTwo()', 'C01/testThree()']
        stderr_lines = [line for line in result.stderr.splitlines() if 'flaked under load' in line]
        summary_lines = [line for line in summary.read_text().splitlines() if line.strip()]
        self.assertEqual(len(stderr_lines), 3, result.stderr)
        self.assertEqual(len(summary_lines), 3, summary.read_text())
        self.assertTrue(all('flaked under load' in line for line in summary_lines), summary_lines)
        for identifier in expected:
            self.assertEqual(sum(identifier in line for line in stderr_lines), 1, stderr_lines)
            self.assertEqual(sum(identifier in line for line in summary_lines), 1, summary_lines)

        clean_result, clean_history, clean_summary, _ = self.run_plan([{}])
        self.assertEqual(clean_result.returncode, 0, clean_result.stderr)
        self.assertEqual(len(clean_history), 1)
        self.assertEqual(clean_summary.read_text(), '')

    def test_a_class_that_fails_alone_keeps_the_run_red_after_one_retry(self):
        cases = [
            ('non-zero retry', {'exit': 70, 'fail_tests': ['PensieveTests/C01/testOne']}),
            ('zero-test retry', {'exit': 0, 'total_count': 0}),
            ('unreadable retry count', {'exit': 0, 'summary_exit': 64}),
        ]
        for label, retry_step in cases:
            with self.subTest(case=label):
                result, history, summary, _ = self.run_plan([
                    {'fail_tests': ['PensieveTests/C01/testOne']},
                    retry_step,
                ])
                self.assertEqual(result.returncode, 65, result.stderr)
                self.assertEqual(len(history), 2, result.stderr)
                self.assertNotIn('flaked under load', result.stderr)
                self.assertEqual(summary.read_text(), '')
                self.assertEqual(len(self.kept_bundles()), 2)
                self.assertEqual(self.kept_markers(), {'0', '1'})

        # Mixed run: C01 passes alone while C04 fails alone.
        mixed, history, summary, _ = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne', 'PensieveTests/C04/testOne']},
            {},
            {'exit': 70, 'fail_tests': ['PensieveTests/C04/testOne']},
        ])
        self.assertEqual(mixed.returncode, 65, mixed.stderr)
        self.assertEqual(len(history), 3, mixed.stderr)
        stderr_flakes = [line for line in mixed.stderr.splitlines() if 'flaked under load' in line]
        self.assertEqual(len(stderr_flakes), 1, mixed.stderr)
        self.assertIn('C01/testOne()', stderr_flakes[0])
        self.assertNotIn('C04/testOne()', stderr_flakes[0])
        self.assertIn('C01/testOne()', summary.read_text())
        self.assertNotIn('C04', summary.read_text())
        self.assertTrue(any('C04' in line and 'failed alone' in line for line in mixed.stderr.splitlines()), mixed.stderr)
        self.assertEqual(len(self.kept_bundles()), 2)
        self.assertEqual(self.kept_markers(), {'0', '2'})

    def test_without_the_switch_a_failed_test_is_never_retried(self):
        plan = [{'fail_tests': ['PensieveTests/C01/testOne']}, {}]
        on_result, on_history, _, _ = self.run_plan(plan, switch='1')
        self.assertEqual(on_result.returncode, 0, on_result.stderr)
        self.assertEqual(len(on_history), 2)
        for value in (None, '', '0'):
            with self.subTest(switch=value):
                result, history, summary, output = self.run_plan(plan, switch=value)
                self.assertEqual(result.returncode, 65, result.stderr)
                self.assertEqual(len(history), 1, result.stderr)
                self.assertEqual(summary.read_text(), '')
                self.assertEqual(output.read_text(), '')

    def test_a_run_naming_no_failed_test_or_over_three_classes_is_not_retried(self):
        no_named, history, summary, output = self.run_plan([{'exit': 65, 'fail_tests': []}])
        self.assertEqual(no_named.returncode, 65, no_named.stderr)
        self.assertEqual(len(history), 1)
        self.assertIn('not retrying', no_named.stderr)
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        four_classes, history, summary, output = self.run_plan([{
            'fail_tests': [
                'PensieveTests/C01/testOne',
                'PensieveTests/C04/testOne',
                'PensieveTests/C07/testOne',
                'PensieveTests/C10/testOne',
            ],
        }])
        self.assertEqual(four_classes.returncode, 65, four_classes.stderr)
        self.assertEqual(len(history), 1)
        self.assertTrue(any('not retrying' in line and '4' in line for line in four_classes.stderr.splitlines()),
                        four_classes.stderr)
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        filtered, history, summary, output = self.run_plan(
            [{'fail_tests': ['PensieveTests/C01/testOne']}, {}],
            '--filter', 'C01',
        )
        self.assertEqual(filtered.returncode, 65, filtered.stderr)
        self.assertEqual(len(history), 1)
        self.assertIn('not retrying', filtered.stderr)
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        three_classes, history, _, _ = self.run_plan([
            {'fail_tests': [
                'PensieveTests/C01/testOne',
                'PensieveTests/C04/testOne',
                'PensieveTests/C07/testOne',
            ]},
            {}, {}, {},
        ])
        self.assertEqual(three_classes.returncode, 0, three_classes.stderr)
        self.assertEqual(len(history), 4, three_classes.stderr)

    def test_a_run_cut_short_after_a_failure_is_not_retried(self):
        cut_short, history, summary, output = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne'], 'omit_classes': ['C10', 'C13']},
            {},
        ])
        self.assertEqual(cut_short.returncode, 65, cut_short.stderr)
        self.assertEqual(len(history), 1)
        self.assertEqual(len(self.kept_bundles()), 1)
        self.assertEqual(self.kept_markers(), {'0'})
        self.assertTrue(
            any('did not finish' in line and '2' in line for line in cut_short.stderr.splitlines()),
            cut_short.stderr,
        )
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        other_status, history, summary, output = self.run_plan([
            {'exit': 66, 'fail_tests': ['PensieveTests/C01/testOne']},
            {},
        ])
        self.assertEqual(other_status.returncode, 66, other_status.stderr)
        self.assertEqual(len(history), 1)
        self.assertEqual(len(self.kept_bundles()), 1)
        self.assertIn('not retrying', other_status.stderr)
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        unnamed_entry, history, summary, output = self.run_plan([
            {
                'fail_tests': ['PensieveTests/C01/testOne'],
                'extra_failures': [{'testName': 'FixtureCrash', 'failureText': 'host crashed'}],
            },
            {},
        ])
        self.assertEqual(unnamed_entry.returncode, 65, unnamed_entry.stderr)
        self.assertEqual(len(history), 1)
        self.assertEqual(len(self.kept_bundles()), 1)
        self.assertIn('not retrying', unnamed_entry.stderr)
        self.assertEqual(summary.read_text(), '')
        self.assertEqual(output.read_text(), '')

        finished, history, _, _ = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne']},
            {},
        ])
        self.assertEqual(finished.returncode, 0, finished.stderr)
        self.assertEqual(len(history), 2)

    def test_each_retry_gets_its_own_temp_folder_git_ceiling_and_lock(self):
        result, history, _, _ = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne', 'PensieveTests/C04/testOne']},
            {},
            {},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(history), 3, result.stderr)
        test_runs = self.root / 'DerivedData/TestRuns'
        temp_roots = [entry['temp_root'] for entry in history]
        run_dirs = [entry['run_dir'] for entry in history]
        self.assertEqual(len(set(temp_roots)), 3, temp_roots)
        self.assertEqual(len(set(run_dirs)), 3, run_dirs)
        for retry in history[1:]:
            self.assertTrue(retry['temp_root_exists'], retry)
            self.assertTrue(retry['temp_root_empty'], retry)
            self.assertEqual(retry['git_ceiling'], retry['temp_root'], retry)
            self.assertFalse(retry['bundle_existed_before'], retry)
            self.assertEqual(Path(retry['run_dir']).parent, test_runs, retry)
            self.assertTrue(retry['active_lock_held'], retry)
            self.assertFalse(Path(retry['temp_root']).exists(), retry)

    def test_a_flake_reports_itself_and_keeps_every_failed_bundle(self):
        flaked, _, _, output = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne']},
            {},
        ])
        self.assertEqual(flaked.returncode, 0, flaked.stderr)
        self.assertEqual(output.read_text(), 'flaked=true\n')

        passed, _, _, output = self.run_plan([{}])
        self.assertEqual(passed.returncode, 0, passed.stderr)
        self.assertEqual(output.read_text(), '')

        stayed_red, _, _, output = self.run_plan([
            {'fail_tests': ['PensieveTests/C01/testOne']},
            {'fail_tests': ['PensieveTests/C01/testOne']},
        ])
        self.assertEqual(stayed_red.returncode, 65, stayed_red.stderr)
        self.assertEqual(output.read_text(), '')

        if self.failed_runs.exists():
            shutil.rmtree(self.failed_runs)
        self.failed_runs.mkdir(parents=True)
        for day in range(1, 6):
            (self.failed_runs / f'2020010{day}T000000Z-1.xcresult').mkdir()
        all_fail, history, _, output = self.run_plan(
            [
                {'fail_tests': [
                    'PensieveTests/C01/testOne',
                    'PensieveTests/C04/testOne',
                    'PensieveTests/C07/testOne',
                ]},
                {'fail_tests': ['PensieveTests/C01/testOne']},
                {'fail_tests': ['PensieveTests/C04/testOne']},
                {'fail_tests': ['PensieveTests/C07/testOne']},
            ],
            reset_failed_runs=False,
        )
        self.assertEqual(all_fail.returncode, 65, all_fail.stderr)
        self.assertEqual(len(history), 4, all_fail.stderr)
        self.assertEqual(output.read_text(), '')
        self.assertEqual(len(self.kept_bundles()), 5)
        self.assertEqual(self.kept_markers(), {'0', '1', '2', '3'})


if __name__ == '__main__':
    unittest.main()

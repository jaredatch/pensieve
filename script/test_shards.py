"""Balance XCTest classes from strict per-test timings; print other shares' classes to skip."""
import math
from pathlib import Path
import re
import sys

HEAVY_CLASSES = frozenset((
    'PensieveTests/SyncBytePreservationTests',
    'PensieveTests/IngestPreflightTests',
    'PensieveTests/ConflictFolderResolutionTests',
    'PensieveTests/SyncConflictResolutionTests',
    'PensieveTests/ConflictResolutionModelTests',
    'PensieveTests/UpstreamHistorySequenceEnumerationTests',
))

DISK_IMAGE_CLASSES = frozenset((
    'PensieveTests/SyncBytePreservationTests',
    'PensieveTests/SkillInstallServiceTests',
    'PensieveTests/ImportFolderTests',
    'PensieveTests/StoreWriteCrashProbeBusyVolumeTests',
    'PensieveTests/FileServiceTests',
    'PensieveTests/ManifestAtomicWriteTests',
))


def _fits_balance(totals, index, weight, limit):
    updated = [total + (weight if i == index else 0.0) for i, total in enumerate(totals)]
    return max(updated) - min(updated) <= limit + 1e-9


def plan(path, count):
    """Place heavy, disk-image, and remaining classes across shares with balanced totals."""
    path = Path(path)
    try:
        lines = path.read_text().splitlines()
    except (OSError, UnicodeError) as error:
        raise ValueError(f'{path}: {error}') from error
    if not lines:
        raise ValueError(f'{path}: empty timings file')
    tests = {}
    for number, line in enumerate(lines, 1):
        fields = line.split()
        if len(fields) != 2 or len(fields[0].split('/')) != 3 or not all(fields[0].split('/')):
            raise ValueError(f'{path}:{number}: expected <target>/<class>/<test> <seconds>')
        identifier, duration = fields
        try:
            seconds = float(duration)
        except ValueError as error:
            raise ValueError(f'{path}:{number}: invalid duration {duration!r}') from error
        if not math.isfinite(seconds) or seconds < 0:
            raise ValueError(f'{path}:{number}: duration must be finite and non-negative')
        if identifier in tests:
            raise ValueError(f'{path}:{number}: repeated identifier {identifier}')
        tests[identifier] = seconds
    weights = {}
    # Sort before summing too: input order must not change floating point ties.
    for identifier, seconds in sorted(tests.items()):
        name = identifier.rsplit('/', 1)[0]
        weights[name] = weights.get(name, 0.0) + seconds
    ordered = sorted(weights, key=lambda name: (-weights[name], name))
    limit = max(weights.values())
    shares = [[] for _ in range(count)]
    totals = [0.0] * count
    disk_counts = [0] * count
    placed = set()

    def place(name, index):
        shares[index].append(name)
        totals[index] += weights[name]
        if name in DISK_IMAGE_CLASSES:
            disk_counts[index] += 1
        placed.add(name)

    for name in ordered:
        if name not in HEAVY_CLASSES:
            continue
        index = min(range(count), key=lambda index: (totals[index], index))
        place(name, index)

    for name in ordered:
        if name not in DISK_IMAGE_CLASSES or name in placed:
            continue
        weight = weights[name]
        candidates = [
            index for index in range(count)
            if _fits_balance(totals, index, weight, limit)
        ] or [min(range(count), key=lambda index: (totals[index], index))]
        index = min(candidates, key=lambda index: (disk_counts[index], totals[index], index))
        place(name, index)

    for name in ordered:
        if name in placed:
            continue
        index = min(range(count), key=lambda index: (totals[index], index))
        place(name, index)

    return [sorted(share) for share in shares]


def main():
    path, shard = sys.argv[1:]
    if not re.fullmatch(r'[0-9]+/[0-9]+', shard):
        return 64
    index, count = map(int, shard.split('/'))
    if not 1 <= index <= count:
        return 64
    try:
        shares = plan(path, count)
    except ValueError as error:
        print(f'test.sh: {error}', file=sys.stderr)
        return 1
    for other, classes in enumerate(shares, 1):
        if other != index:
            for name in classes:
                print(name)
    return 0


if __name__ == '__main__':
    sys.exit(main())

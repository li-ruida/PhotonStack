#!/usr/bin/env python3
"""Record or verify a complete deep-sky run against an independent engine build."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import time
import tempfile


def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            result.update(block)
    return result.hexdigest()


def interrupt_at_stack(args, command):
    """Interrupt only the child we just launched, then retain its analysis for a fresh run."""
    with tempfile.TemporaryDirectory(dir=args.output) as tmp:
        run = Path(tmp) / 'first'
        checkpoint = run / 'analysis-cache.bin'
        log = args.output / 'interrupted.log'
        with log.open('wb') as stream, subprocess.Popen(
                [*command, '--output-dir', run.resolve()], stdout=stream, stderr=stream) as proc:
            try:
                deadline = time.monotonic() + 1800
                while proc.poll() is None and time.monotonic() < deadline:
                    if shutil.disk_usage(args.output).free < args.reserve_gib * (1 << 30):
                        raise RuntimeError('Disk space reserve reached')
                    if checkpoint.is_file() and b'"stage":"stack-' in log.read_bytes():
                        proc.kill()
                        if proc.wait() < 0:
                            target = args.output / 'checkpoint.bin'
                            checkpoint.rename(target)
                            checkpoint.with_suffix('.bin.sha256').rename(target.with_suffix('.bin.sha256'))
                            return target
                        break
                    time.sleep(.05)
                raise RuntimeError('No interruptible stack with a completed analysis checkpoint')
            finally:
                if proc.poll() is None:
                    proc.kill()


def record(args):
    args.output.mkdir(parents=True, exist_ok=False)
    destination = args.output / 'result'
    argv = [args.engine.resolve(), 'deep-sky', '--recipe', args.recipe.resolve(),
            '--compute-backend', args.backend]
    if args.retry_after_analysis:
        checkpoint = interrupt_at_stack(args, argv)
        argv += ['--analysis-cache', checkpoint.resolve()]
    argv += ['--output-dir', destination.resolve()]
    peak_spill = 0
    start = time.monotonic()
    with (args.output / 'run.log').open('wb') as log, subprocess.Popen(argv, stdout=log, stderr=log) as proc:
        try:
            while proc.poll() is None:
                sizes = []
                for file in (destination / '.aligned-work').glob('*'):
                    try:
                        sizes.append(file.stat().st_size)
                    except FileNotFoundError:
                        pass
                peak_spill = max(peak_spill, sum(sizes))
                if shutil.disk_usage(args.output).free < args.reserve_gib * (1 << 30):
                    raise RuntimeError('Disk space reserve reached')
                try:
                    proc.wait(timeout=.5)
                except subprocess.TimeoutExpired:
                    pass
        except BaseException:
            if proc.poll() is None:
                proc.terminate()
            raise
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, argv)
    elapsed = time.monotonic() - start
    report = json.loads((destination / 'report.json').read_text())
    perf = json.loads((destination / 'performance.json').read_text())
    if not report['success'] or not perf['success'] or (destination / '.aligned-work').exists():
        raise RuntimeError('Workflow failed or left intermediate files')
    if args.retry_after_analysis and not report.get('analysisReused'):
        raise RuntimeError('Worker did not reuse the checkpoint')
    files = {p.name: digest(p) for p in sorted(destination.iterdir())
             if p.suffix.lower() in {'.fits', '.tiff', '.tif', '.xisf'}}
    if not files or Path(report['master']).name not in files:
        raise RuntimeError('Missing master')
    frames = json.dumps(report['frames'], sort_keys=True, separators=(',', ':'), allow_nan=False)
    evidence = dict(recipe=digest(args.recipe), backend=args.backend, frames=len(report['frames']),
                    selected=report['selectedCount'], reference=report['referenceIndex'],
                    crop=report['crop'], frameReports=hashlib.sha256(frames.encode()).hexdigest(),
                    images=files)
    result = dict(engine=digest(args.engine), elapsedSeconds=elapsed,
                  sampledPeakSpillBytes=peak_spill, performance=perf, evidence=evidence,
                  analysisReused=report.get('analysisReused', False))
    if args.baseline:
        previous = json.loads((args.baseline / 'summary.json').read_text())['evidence']
        result['differences'] = sorted(k for k in previous.keys() | evidence.keys()
                                       if previous.get(k) != evidence.get(k))
    (args.output / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
    print(f"{args.output.name}: {elapsed:.2f}s, {evidence['selected']}/{evidence['frames']} selected, "
          f"sampled peak spill {peak_spill / 2**30:.2f} GiB", flush=True)
    if result.get('differences'):
        raise SystemExit('Changed fields: ' + ', '.join(result['differences']))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('engine', 'recipe', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--backend', choices=['auto', 'cpu', 'metal'], default='auto')
    parser.add_argument('--baseline', type=Path, help='Earlier output directory to verify')
    parser.add_argument('--reserve-gib', type=int, default=12)
    parser.add_argument('--retry-after-analysis', action='store_true',
                        help='Kill the first child during stacking and verify the retry uses its checkpoint')
    record(parser.parse_args())

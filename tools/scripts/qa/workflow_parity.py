#!/usr/bin/env python3
"""Record or verify a complete deep-sky run against an independent engine build."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
from statistics import median
import subprocess
import time
import tempfile


def digest(path):
    result = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            result.update(block)
    return result.hexdigest()


def input_digests(recipe):
    """Check exported light paths outside the timed run, including on engines without cache support."""
    paths = [Path(json.loads(line.split(maxsplit=1)[1])) for line in recipe.read_text(encoding="utf-8").splitlines()
             if line.split(maxsplit=1)[:1] == ["input"]]
    if not paths or any(not path.is_absolute() for path in paths):
        raise ValueError("--verify-inputs needs an exported recipe with absolute light paths")
    return [digest(path) for path in paths]


def interrupt_at_stack(args, command, environment):
    """Interrupt only the child we just launched, then retain its analysis for a fresh run."""
    with tempfile.TemporaryDirectory(dir=args.output) as tmp:
        run = Path(tmp) / 'first'
        checkpoint = run / 'analysis-cache.bin'
        log = args.output / 'interrupted.log'
        with log.open('wb') as stream, subprocess.Popen(
                [*command, '--output-dir', run.resolve()], stdout=stream, stderr=stream, env=environment) as proc:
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
    before = input_digests(args.recipe) if args.verify_inputs else None
    environment = os.environ.copy()
    overrides = {'PHOTONSTACK_SOURCE_STORAGE': args.source_storage, 'PHOTONSTACK_WORK_STORAGE': args.work_storage,
                 'PHOTONSTACK_OPTIONAL_MEMORY_BYTES': str(args.memory_mib << 20) if args.memory_mib is not None else None}
    environment.update({k: v for k, v in overrides.items() if v is not None})
    argv = [args.engine.resolve(), 'deep-sky', '--recipe', args.recipe.resolve(),
            '--compute-backend', args.backend]
    if args.analyze_only:
        argv += ['--analyze-only']
    if args.retry_after_analysis:
        checkpoint = interrupt_at_stack(args, argv, environment)
        argv += ['--analysis-cache', checkpoint.resolve()]
    argv += ['--output-dir', destination.resolve()]
    peak_spill = 0
    start = time.monotonic()
    with (args.output / 'run.log').open('wb') as log, subprocess.Popen(
            argv, stdout=log, stderr=log, env=environment) as proc:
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
    accelerated = [stage['name'] for stage in perf.get('stages', [])
                   if stage.get('executed') and ('metal' in stage['backend'] or stage.get('gpuSeconds', 0) > 0)]
    transfers = perf.get('accelerator', {})
    if args.backend == 'cpu' and (accelerated or any(transfers.values())):
        raise RuntimeError('CPU-only run unexpectedly used an accelerator')
    if args.require_accelerator and not accelerated:
        raise RuntimeError('No accelerated stage executed. Check device availability and workload eligibility.')
    if args.require_shared_output and not transfers.get('sharedOutputBytes'):
        raise RuntimeError('No accelerated output used shared storage')
    if args.retry_after_analysis and not report.get('analysisReused'):
        raise RuntimeError('Worker did not reuse the checkpoint')
    files = {p.name: digest(p) for p in sorted(destination.iterdir())
             if p.suffix.lower() in {'.fits', '.tiff', '.tif', '.xisf'}}
    if args.analyze_only:
        if files or report.get('master'):
            raise RuntimeError('Unexpected products in analysis-only mode')
    elif not files or Path(report['master']).name not in files:
        raise RuntimeError('Missing master')
    frames = json.dumps(report['frames'], sort_keys=True, separators=(',', ':'), allow_nan=False)
    evidence = dict(recipe=digest(args.recipe), backend=args.backend, frames=len(report['frames']),
                    selected=report['selectedCount'], reference=report['referenceIndex'],
                    crop=report['crop'], frameReports=hashlib.sha256(frames.encode()).hexdigest(),
                    images=files)
    if before is not None:
        if len(before) != evidence['frames'] or input_digests(args.recipe) != before:
            raise RuntimeError('Light inputs changed or input count differs from the frame report')
        evidence['inputDigests'] = before
    result = dict(engine=digest(args.engine), elapsedSeconds=elapsed,
                  storageEnvironment={k: environment.get(k) for k in overrides},
                  sampledPeakSpillBytes=peak_spill, performance=perf, evidence=evidence,
                  analysisReused=report.get('analysisReused', False), acceleratedStages=accelerated)
    if args.baseline:
        baseline = json.loads((args.baseline / 'summary.json').read_text())
        previous = baseline['evidence']
        result['differences'] = sorted(k for k in previous.keys() | evidence.keys()
                                       if previous.get(k) != evidence.get(k))
        result['changes'] = {}
        for group, keys in [('performance', ('wallSeconds', 'peakResidentBytes')),
                            ('io', ('lightReads', 'repeatReads', 'decodedHits', 'guardHits',
                                    'deferredFrames', 'sourceWindowBytes', 'spillBytes', 'readCalls', 'readBytes')),
                            ('accelerator', ('sharedInputBytes', 'sharedOutputBytes', 'copiedInputBytes',
                                             'copiedOutputBytes', 'bufferAllocations', 'bufferReuses', 'declined'))]:
            old = baseline['performance'] if group == 'performance' else baseline['performance'].get(group, {})
            new = perf if group == 'performance' else perf.get(group, {})
            for key in keys:
                if key in old and key in new:
                    result['changes'][key] = new[key] - old[key]
    (args.output / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
    print(f"{args.output.name}: {elapsed:.2f}s, {evidence['selected']}/{evidence['frames']} selected, "
          f"sampled peak spill {peak_spill / 2**30:.2f} GiB", flush=True)
    if result.get('differences'):
        raise SystemExit('Changed fields: ' + ', '.join(result['differences']))
    if args.max_spill_mib is not None:
        written = perf.get('io', {}).get('spillBytes')
        if not isinstance(written, int) or written < 0:
            raise SystemExit('Missing cumulative spill byte count')
        if written > args.max_spill_mib << 20:
            raise SystemExit(f'Wrote {written} temporary bytes, above the {args.max_spill_mib} MiB limit')
    if args.max_peak_rss_mib is not None:
        peak = perf.get('peakResidentBytes')
        if not isinstance(peak, int) or peak <= 0:
            raise SystemExit('Missing peak resident memory measurement')
        if peak > args.max_peak_rss_mib << 20:
            raise SystemExit(f'Peak RSS {peak} bytes exceeds {args.max_peak_rss_mib} MiB')
    if args.require_source_windows:
        io = perf.get('io', {})
        if not (io.get('deferredFrames', 0) > 0 and io.get('sourceWindowBytes', 0) > 0):
            raise SystemExit('Candidate did not reconstruct any selected frames from source windows')
    return result


def paired_runs(args):
    """Alternate the two engines, keeping only reports and logs between runs."""
    args.output.mkdir(parents=True, exist_ok=False)
    engines = {'reference': args.reference_engine, 'candidate': args.engine}
    versions = {name: digest(path) for name, path in engines.items()}
    timings = {name: [] for name in engines}
    baseline = None
    for pair in range(args.pairs):
        order = reversed(engines) if pair % 2 else engines
        for name in order:
            run = argparse.Namespace(**vars(args))
            run.engine = engines[name]
            if name == 'reference':
                run.max_spill_mib = None
                run.max_peak_rss_mib = None
                run.require_source_windows = False
            run.baseline = baseline
            saved = args.output / f'{pair + 1:02d}-{name}'
            with tempfile.TemporaryDirectory(dir=args.output) as scratch:
                run.output = Path(scratch) / saved.name
                try:
                    result = record(run)
                finally:
                    saved.mkdir()
                    for filename in ('summary.json', 'run.log', 'interrupted.log'):
                        source = run.output / filename
                        if source.is_file():
                            source.rename(saved / filename)
            if result['engine'] != versions[name]:
                raise RuntimeError(f'{name} engine changed during the benchmark')
            # All repetitions must agree with the first reference, including
            # the reference engine when it runs second in a later pair.
            if baseline is None:
                baseline = saved
            timings[name].append(result['performance'])

    def summarize(runs):
        elapsed = [run['wallSeconds'] for run in runs]
        stages = [{s['name']: s for s in run['stages']} for run in runs]
        names = set.intersection(*(set(sample) for sample in stages))
        def stage_medians(metric):
            return {key: median(s[key][metric] for s in stages) for key in sorted(names)
                    if all(metric in s[key] for s in stages)}

        return dict(seconds=elapsed, medianSeconds=median(elapsed),
                    medianPeakBytes=median(run['peakResidentBytes'] for run in runs),
                    medianStageSeconds=stage_medians('wallSeconds'),
                    medianStageCPUSeconds=stage_medians('threadCPUSeconds'),
                    medianIO={key: median(run['io'][key] for run in runs)
                              for key in ('lightReads', 'repeatReads', 'decodedHits', 'guardHits',
                                          'deferredFrames', 'sourceWindowBytes', 'spillBytes', 'readBytes')
                              if all(key in run.get('io', {}) for run in runs)})

    comparison = {name: dict(engine=versions[name], **summarize(runs)) for name, runs in timings.items()}
    old, new = (comparison[name]['medianSeconds'] for name in ('reference', 'candidate'))
    comparison['deltaSeconds'] = new - old
    (args.output / 'comparison.json').write_text(json.dumps(comparison, indent=2) + '\n')
    print(f'{args.pairs} pairs, matching evidence. Median {old:.3f}s -> {new:.3f}s ({new - old:+.3f}s)')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ('engine', 'recipe', 'output'):
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--backend', choices=['auto', 'cpu', 'metal'], default='auto')
    comparison = parser.add_mutually_exclusive_group()
    comparison.add_argument('--baseline', type=Path, help='Earlier output directory to verify')
    comparison.add_argument('--reference-engine', type=Path, help='Alternate two engines and compare all runs')
    parser.add_argument('--pairs', type=int, help='Run pairs with --reference-engine (default 4)')
    parser.add_argument('--reserve-gib', type=int, default=12)
    parser.add_argument('--verify-inputs', action='store_true', help='Hash light inputs before and after the timed run')
    parser.add_argument('--require-accelerator', action='store_true',
                        help='Fail if an eligible benchmark silently ran entirely on the CPU')
    parser.add_argument('--require-shared-output', action='store_true',
                        help='Require a shared output on a known unified-memory benchmark')
    parser.add_argument('--memory-mib', type=int, help='Limit optional memory, including zero for the spill path')
    parser.add_argument('--max-spill-mib', type=int,
                        help='Fail if the candidate writes more registered temporary data than this limit')
    parser.add_argument('--max-peak-rss-mib', type=int, help='Limit measured candidate peak RSS in MiB')
    parser.add_argument('--require-source-windows', action='store_true',
                        help='Require actual FITS source window reads during candidate integration')
    for kind in ('source', 'work'):
        parser.add_argument('--' + kind + '-storage', choices=['local', 'ssd', 'hdd', 'network'])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--analyze-only', action='store_true', help='Compare frame reports without integration')
    mode.add_argument('--retry-after-analysis', action='store_true',
                      help='Kill the first child during stacking and verify the retry uses its checkpoint')
    options = parser.parse_args()
    if options.require_shared_output:
        options.require_accelerator = True
    if options.backend == 'cpu' and options.require_accelerator:
        parser.error('Acceleration checks require an auto or metal run')
    if options.memory_mib is not None and not 0 <= options.memory_mib < (1 << 44):
        parser.error('--memory-mib must fit an unsigned 64-bit byte count')
    if options.max_spill_mib is not None and (options.max_spill_mib < 0 or options.analyze_only):
        parser.error('--max-spill-mib needs a nonnegative limit and a full stack')
    if options.max_peak_rss_mib is not None and options.max_peak_rss_mib <= 0:
        parser.error('--max-peak-rss-mib requires a positive limit')
    if options.require_source_windows and options.analyze_only:
        parser.error('--require-source-windows needs a full stack')
    if options.pairs is not None and (not options.reference_engine or options.pairs < 1):
        parser.error('--pairs requires --reference-engine and a positive count')
    if options.reference_engine:
        options.pairs = options.pairs or 4
        paired_runs(options)
    else:
        record(options)

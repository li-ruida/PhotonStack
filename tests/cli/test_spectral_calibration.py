"""Independent analytic spectrum / TAN / Gaussian FITS and saved-SPCC workflow oracle."""
import hashlib
import math
from pathlib import Path
import struct
import tempfile
import unittest
from test_channels import read, write, run


def sha(path): return hashlib.sha256(path.read_bytes()).hexdigest()


def tiff16(path):
    data=path.read_bytes(); endian='<' if data[:2]==b'II' else '>'
    assert data[:2] in [b'II', b'MM'] and struct.unpack_from(endian+'H',data,2)[0]==42
    offset=struct.unpack_from(endian+'I',data,4)[0]; tags={}
    for i in range(struct.unpack_from(endian+'H',data,offset)[0]):
        at=offset+2+12*i; tag, kind, count=struct.unpack_from(endian+'HHI',data,at)
        if kind not in [3,4]: continue
        size, code=(2,'H') if kind==3 else (4,'I')
        ptr=at+8 if size*count<=4 else struct.unpack_from(endian+'I',data,at+8)[0]
        tags[tag]=struct.unpack_from(endian+str(count)+code,data,ptr)
    assert tags[259]==(1,) and set(tags[258])=={16} and tags.get(284,(1,))==(1,)
    payload=b''.join(data[o:o+n] for o,n in zip(tags[273],tags[279]))
    values=struct.unpack(endian+str(len(payload)//2)+'H',payload)
    return tags[256][0],tags[257][0],tags[277][0],values


def integral(a, b, low, high):
    slope = (b-a)/400
    return (a-350*slope)*(high*high-low*low)/2+slope*(high**3-low**3)/3


def fixture(root, count=64, photon_flux=None):
    bands = [(600, 700), (500, 600), (400, 500)]
    profile = ['PhotonStack-SpectralProfile-1', '"Analytic test" "broadband" "synthetic" "Analytic top-hat responses" "CC0"']
    for lo, hi in bands: profile += ['1', '2', f'{lo} 1', f'{hi} 1']
    profile += ['"Flat F_lambda" "Analytic constant spectrum" "CC0"', '2', '350 2', '750 2']
    (root/'profile.txt').write_text('\n'.join(profile)+'\n')
    catalog = ['PhotonStack-SpectralCatalog-1', '"Synthetic stars" 2026.5 "Independent inverse TAN and analytic spectra" "CC0"', str(count)]
    width = height = 360
    planes = [[-10+.001*x-.002*y+c for y in range(height) for x in range(width)] for c in range(3)]
    gain = [1.4, 1, .7]
    for i in range(64):
        x, y = 40.2+40*(i % 8), 40.3+40*(i//8)
        a, b = 1+.05*(i % 8), 1+.05*(i//8)
        xi, eta = math.radians((x+1-180)*-.001), math.radians((y+1-180)*.001)
        dec = math.radians(20)
        denominator = math.cos(dec)-eta*math.sin(dec)
        ra = 30+math.degrees(math.atan2(xi, denominator))
        de = math.degrees(math.atan2(math.sin(dec)+eta*math.cos(dec), math.hypot(denominator, xi)))
        if i < count:
            catalog += [f'"{i}" {ra:.17g} {de:.17g} 2', f'350 {a:.17g} .001', f'750 {b:.17g} .001']
        fluxes = photon_flux(a, b) if photon_flux else [integral(a, b, lo, hi) for lo, hi in bands]
        amplitudes = [f/(300*g) for f, g in zip(fluxes, gain)]
        for dy in range(-12, 13):
            for dx in range(-12, 13):
                px, py = int(x)+dx, int(y)+dy
                g = math.exp(-((px-x)**2+(py-y)**2)/4.5)
                for c in range(3): planes[c][py*width+px] += amplitudes[c]*g
    (root/'catalog.txt').write_text('\n'.join(catalog)+'\n')
    coverage = [1.]*(width*height); coverage[1] = .25
    values = sum(planes, [])+coverage
    wcs = {'NAXIS': 3, 'NAXIS3': 4, 'PSCOLOR': "'LINEAR-SRGB'", 'CTYPE1': "'RA---TAN'", 'CTYPE2': "'DEC--TAN'",
           'RADESYS': "'ICRS'", 'CRPIX1': 180, 'CRPIX2': 180, 'CRVAL1': 30, 'CRVAL2': 20,
           'CD1_1': -.001, 'CD1_2': 0, 'CD2_1': 0, 'CD2_2': .001}
    write(root/'source.fits', values, width, height, wcs)
    return gain, bands


def calibrate(root, name='result', *options, ok=True):
    return run('spcc', '--input', root/'source.fits', '--profile', root/'profile.txt', '--catalog', root/'catalog.txt',
               '--output-dir', root/name, *options, ok=ok)


class SpectralCalibration(unittest.TestCase):
    def test_component_filter_scope_survives_review_and_replay(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fixture(root)
            profile = root/'profile.txt'
            lines = profile.read_text().splitlines()
            lines[1] = lines[1].replace('"broadband"', '"filtered"')
            # This curve transmits the complete analytic fixture unchanged.
            for index in (10, 6, 2):
                lines[index] = '2'
                lines[index+4:index+4] = ['4', '350 0', '400 1', '700 1', '750 0']
            profile.write_text('\n'.join(lines)+'\n')
            report = calibrate(root)['report']
            self.assertTrue(report['fit']['valid'])
            self.assertEqual(report['profile']['mode'], 'filtered')
            self.assertIn('absolute flux', report['limitations'][-1])
            result = root/'result'
            preview = run('review-preview', '--input', result/'calibrated.fits', '--fits-preview', 'spectral',
                          '--output', root/'filtered.tiff')
            self.assertEqual(preview['spcc']['mode'], 'filtered')
            self.assertEqual(preview['spcc']['limitations'], report['limitations'][-1:])
            run('spcc-replay', '--recipe', result/'recipe.txt', '--output-dir', root/'replay')
            self.assertEqual(sha(result/'report.json'), sha(root/'replay/report.json'))

    def test_spectral_review_preserves_the_verified_calibration(self):
        with tempfile.TemporaryDirectory(prefix='spectral review ') as d:
            root = Path(d)
            _, bands = fixture(root)
            report = calibrate(root)['report']
            master = root/'result/calibrated.fits'
            original = sha(master)
            args = ['review-preview', '--input', master, '--fits-preview', 'spectral', '--preview-depth', '16']
            output = root/'review.tiff'
            result = run(*args, '--output', output)
            self.assertEqual(result['appliedMode'], 'spectral')
            self.assertTrue(result['stretched'] and result['hasIncompleteCoverage'])
            self.assertGreater(result['skyCells'], 0)
            self.assertEqual(result['stellarGains'], [1, 1, 1])
            self.assertEqual(result['redShift'], [0, 0])
            self.assertEqual(result['blueShift'], [0, 0])
            self.assertEqual(result['stellarCorrections'], 0)
            self.assertEqual(result['stellarReferences'], 0)
            spcc = result['spcc']
            for key in ['training', 'validation', 'gains']:
                self.assertEqual(spcc[key], report['fit'][key])
            self.assertEqual(spcc['profileName'], report['profile']['name'])
            self.assertEqual(spcc['quality'], report['profile']['quality'])
            self.assertEqual(spcc['whiteName'], report['profile']['whiteName'])
            self.assertEqual(spcc['sourceSHA'], report['sourceSHA'])
            self.assertEqual(spcc['profileSHA'], report['profile']['sha'])
            self.assertEqual(spcc['catalogSHA'], report['catalog']['sha'])
            self.assertEqual(spcc['calibratedSHA'], original)
            for command, name in [('spcc-preview', 'original.tiff'), ('spcc-export', 'linear.fits')]:
                other = run(command, '--recipe', master.parent/'recipe.txt', '--output', root/name)
                self.assertEqual(other['spcc'], spcc)
            w, h, n, pixels = tiff16(output)
            self.assertEqual((w, h, n), (360, 360, 4))
            self.assertAlmostEqual(pixels[7] / 65535, .25, delta=1/65535)
            # A flat spectrum is the fixture's white reference. The
            # unequal sky pedestals should not tint this calibrated star.
            center = (160*w+160)*n
            star = pixels[center:center+3]
            self.assertGreater(min(star), 16000)
            self.assertLess(max(star) - min(star), 1200)
            # Compare red and blue stars with independent band integrals
            # after inverting the display transfer. A second white balance
            # or a common desaturation would fail even if white stayed grey.
            for x, y, a, b in [(40, 320, 1, 1.35), (320, 40, 1.35, 1)]:
                i = (y*w+x)*n
                rgb = [((code/65535 + .055)/1.055)**2.4 for code in pixels[i:i+3]]
                model = [integral(a, b, *band)/integral(2, 2, *band) for band in bands]
                for channel in (0, 2):
                    self.assertAlmostEqual(rgb[channel]/rgb[1], model[channel]/model[1], delta=.001)
            trimmed = run(*args, '--output', root/'trimmed.tiff', '--trim-coverage', 'full')
            self.assertEqual(trimmed['coverageCrop'], {'x': 0, 'y': 1, 'width': w, 'height': h-1})
            self.assertEqual(trimmed['spcc'], spcc)
            self.assertEqual(tiff16(root/'trimmed.tiff')[3], pixels[w*n:])
            ordinary = run('review-preview', '--input', master, '--fits-preview', 'neutral',
                           '--output', root/'neutral.tiff')
            self.assertEqual(ordinary['appliedMode'], 'neutral')
            self.assertNotIn('spcc', ordinary)
            self.assertEqual(sha(master), original)
            intact = sha(output)
            run(*args, '--output', output, ok=False)
            self.assertEqual(sha(output), intact)

    def test_structure_keeps_the_bound_response_and_avoids_a_second_fit(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fixture(root)
            report = calibrate(root)['report']
            src = root/'source.fits'
            master = root/'result/calibrated.fits'
            original = sha(master)
            def render(source, mode, ok=True):
                return run('review-preview', '--input', source, '--fits-preview', mode, '--preview-depth', '16',
                           '--output', root/(mode+'.tiff'), ok=ok)
            render(src, 'spectral-structure', ok=False)
            render(master, 'structure', ok=False)
            ordinary = render(src, 'structure')
            self.assertEqual(ordinary['appliedMode'], 'structure')
            self.assertNotIn('spcc', ordinary)
            preview = render(master, 'spectral-structure')
            self.assertEqual(preview['appliedMode'], 'spectral-structure')
            self.assertEqual(preview['spcc']['gains'], report['fit']['gains'])
            self.assertEqual(preview['spcc']['calibratedSHA'], original)
            self.assertEqual(preview['stellarGains'], [1,1,1])
            self.assertEqual(preview['stellarReferences'], 0)
            self.assertEqual(preview['redShift'], [0,0])
            self.assertEqual(preview['blueShift'], [0,0])
            self.assertEqual(sha(master), original)
            self.assertEqual(tiff16(root/'spectral-structure.tiff')[:2], (360,360))
            for mode, source, current in [('structure', src, ordinary), ('spectral-structure', master, preview)]:
                self.assertEqual(current['renderVersion'], 4)
                args = ['review-preview', '--input', source, '--fits-preview', mode, '--preview-depth', '16']
                outputs = {}
                for version in (2, 3, 4):
                    path = root/f'{mode}-v{version}.tiff'
                    result = run(*args, '--render-version', version, '--output', path)
                    self.assertEqual(result['renderVersion'], version)
                    self.assertEqual(result.get('spcc'), current.get('spcc'))
                    outputs[version] = sha(path)
                self.assertEqual(outputs[4], sha(root/(mode+'.tiff')))
                self.assertEqual(len(set(outputs.values())), 3, 'A saved transfer rendered with another version')
                invalid = root/'invalid.tiff'
                for options in [('--render-version', '5'), ('--render-version', '2', '--render-version', '3'),
                                ('--render-version', '4', '--render-version', '4')]:
                    run(*args, *options, '--output', invalid, ok=False)
                    self.assertFalse(invalid.exists())
            for version in (2, 3, 4):
                run('review-preview', '--input', src, '--fits-preview', 'neutral', '--render-version', version,
                    '--output', root/'invalid.tiff', ok=False)
                self.assertFalse((root/'invalid.tiff').exists())
            self.assertEqual(sha(master), original)
            (root/'spectral-structure.tiff').unlink()
            (root/'result/catalog.txt').write_bytes(b'damaged')
            render(master, 'spectral-structure', ok=False)
            self.assertFalse((root/'spectral-structure.tiff').exists())

    def test_spectral_review_requires_bound_linear_product(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fixture(root)
            calibrate(root)
            master = root/'result/calibrated.fits'
            copy = root/'calibrated.fits'
            copy.write_bytes(master.read_bytes())
            output = root/'invalid.tiff'
            def reject(source):
                message = run('review-preview', '--input', source, '--output', output,
                              '--fits-preview', 'spectral', ok=False)
                self.assertIn('SpectralInputInvalid', message)
                self.assertFalse(output.exists())
            for source in [root/'source.fits', copy, root/'result/after.tiff']:
                reject(source)
            for changed in [root/'source.fits', root/'result/profile.txt', root/'result/catalog.txt',
                            root/'result/report.json', master]:
                before = changed.read_bytes()
                changed.write_bytes(before + b'changed')
                reject(master)
                changed.write_bytes(before)

    def test_optional_response_license_is_preserved_and_bound_to_replay(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d); fixture(root)
            license = root/'response-source-license.txt'
            content = b'Original response license\nRetain this text with the response data.\n'
            license.write_bytes(content)
            calibrate(root)
            result = root/'result'; recipe = result/'recipe.txt'
            self.assertEqual((result/license.name).read_bytes(), content)
            self.assertIn('dependency response-source-license.txt '+sha(license), recipe.read_text())
            replay = root/'replay'
            run('spcc-replay', '--recipe', recipe, '--output-dir', replay)
            for p in result.iterdir(): self.assertEqual(p.read_bytes(), (replay/p.name).read_bytes())
            (result/license.name).write_bytes(b'changed')
            run('spcc-inspect', '--recipe', recipe, ok=False)
            run('spcc-replay', '--recipe', recipe, '--output-dir', root/'bad', ok=False)
            self.assertFalse((root/'bad').exists())

    def test_fresh_fit_rejects_a_saved_product_even_if_review_is_damaged(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fixture(root)
            calibrate(root)
            package = root/'result'
            product = package/'calibrated.fits'
            alias = root/'alias.fits'
            alias.symlink_to(product)
            args = ['--profile', root/'profile.txt', '--catalog', root/'catalog.txt', '--output-dir', root/'second']
            run('spcc', '--input', product, *args, ok=False)
            recipe = package/'recipe.txt'
            recipe.write_bytes(recipe.read_bytes().replace(b'\r\n', b'\n').replace(b'\n', b'\r\n'))
            (package/'report.json').unlink()
            run('spcc', '--input', alias, *args, ok=False)
            self.assertFalse((root/'second').exists())
            # An unrelated program's file name cannot make an ordinary FITS a saved SPCC result.
            (root/'recipe.txt').write_text('Unrelated recipe\n')
            (root/'source.fits').rename(root/'calibrated.fits')
            self.assertTrue(run('spcc', '--input', root/'calibrated.fits', *args)['report']['fit']['valid'])

    def test_scientific_pixels_reopen_replay_export_and_shared_display(self):
        with tempfile.TemporaryDirectory(prefix='spectral space ') as d:
            root = Path(d); gains, bands = fixture(root)
            original = sha(root/'source.fits')
            result = calibrate(root)['report']; fit = result['fit']
            self.assertTrue(fit['valid']); self.assertEqual(fit['training']+fit['validation'], 64)
            self.assertEqual(fit['validation'], 12); self.assertGreaterEqual(fit['regions'], 4)
            for c in range(3):
                self.assertAlmostEqual(fit['instrumentGains'][c], gains[c], delta=3e-7)
            white = [integral(2, 2, *b) for b in bands]
            for actual, g, w in zip(fit['gains'], gains, white):
                self.assertAlmostEqual(actual, g/(w/white[1]), delta=3e-7)
            h, before = read(root/'source.fits'); output_header, after = read(root/'result/calibrated.fits')
            self.assertEqual(after[3], before[3]); self.assertLess(after[0][0], 0)
            for c in range(3):
                expected = tuple(struct.unpack('>f', struct.pack('>f', v*fit['gains'][c]))[0] for v in before[c])
                self.assertEqual(after[c], expected)
            for k in ['CTYPE1', 'CTYPE2', 'CRPIX1', 'CRPIX2', 'CRVAL1', 'CRVAL2', 'CD1_1', 'CD2_2', 'PSCOLOR']:
                if k.startswith(('CR', 'CD')): self.assertEqual(float(h[k]), float(output_header[k]))
                else: self.assertEqual(h[k].strip("' "), output_header[k].strip("' "))
            inspected = run('spcc-inspect', '--recipe', root/'result/recipe.txt', '--expected-sha', original)
            self.assertEqual(result, inspected['report'])
            run('spcc-replay', '--recipe', root/'result/recipe.txt', '--output-dir', root/'replay')
            self.assertEqual({p.name: p.read_bytes() for p in (root/'result').iterdir()},
                             {p.name: p.read_bytes() for p in (root/'replay').iterdir()})
            run('spcc-export', '--recipe', root/'result/recipe.txt', '--output', root/'export.fits')
            self.assertEqual((root/'export.fits').read_bytes(), (root/'result/calibrated.fits').read_bytes())
            run('spcc-preview', '--recipe', root/'result/recipe.txt', '--output', root/'display.tiff')
            self.assertEqual((root/'display.tiff').read_bytes(), (root/'result/after.tiff').read_bytes())
            run('spcc-preview', '--recipe', root/'result/recipe.txt', '--output', root/'full.tiff', '--full-resolution', '1')
            self.assertEqual((root/'full.tiff').read_bytes(), (root/'result/after.tiff').read_bytes())
            run('spcc-preview', '--recipe', root/'result/recipe.txt', '--output', root/'bad.tiff', '--full-resolution', '2', ok=False)
            run('spcc-preview', '--recipe', root/'result/recipe.txt', '--output', root/'display.tiff', ok=False)
            run('spcc-preview', '--recipe', root/'result/recipe.txt', '--output', root/'wrong.fits', ok=False)
            self.assertEqual(sha(root/'source.fits'), original)
            for p in ['before.tiff', 'after.tiff']: self.assertGreater((root/'result'/p).stat().st_size, 1000)
            self.assertIn('shared', result['preview']['transfer'])
            low,high=result['preview']['low'],result['preview']['high']
            span=max(high-low,1e-12)
            for name,planes,applied in [('before',before,[1,1,1]),('after',after,fit['gains'])]:
                w,h,n,values=tiff16(root/'result'/(name+'.tiff'))
                self.assertEqual((w,h,n),(360,360,4))
                maximum=0
                for i in range(w*h):
                    if planes[3][i] < 1: continue
                    for c in range(3):
                        value=math.asinh(10*max(0,(planes[c][i]-low*applied[c])/span))/math.asinh(10)
                        expected=round(max(0,min(1,value))*65535)
                        maximum=max(maximum,abs(values[i*n+c]-expected))
                self.assertLessEqual(maximum,1, 'preview does not use one transformed black reference and shared scale')

    def test_invalid_inputs_exclusions_and_existing_outputs(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d); fixture(root)
            for i, options in enumerate([('--radius', '20'), ('--min-snr', 'nan'), ('--exclude', 'missing'),
                                         ('--exclude', '0,0'), ('--exclude', '0,'), ('--expected-sha', '0'*64),
                                         ('--radius', '8', '--radius', '9'), ('--recipe', 'unexpected'),
                                         ('--max-center-offset', '0'), ('--max-spectral-error', '.6'),
                                         ('--max-aperture-color-change', '.3'), ('--max-validation-log-error', 'nan')]):
                calibrate(root, str(i), *options, ok=False)
                self.assertFalse((root/str(i)).exists())
            report=calibrate(root, 'excluded', '--exclude', '0,7')['report']
            self.assertTrue(report['fit']['valid'])
            self.assertEqual([s['id'] for s in report['stars'] if s['status']=='excluded'], ['0', '7'])
            limits=calibrate(root, 'limits', '--max-center-offset', '1.5', '--max-spectral-error', '.08',
                             '--max-aperture-color-change', '.025', '--max-validation-log-error', '.18')['report']
            self.assertTrue(limits['fit']['valid'])
            for k,v in [('maxCenterOffset',1.5),('maxRelativeSpectralError',.08),('maxApertureColorChange',.025),('maxValidationLogError',.18)]:
                self.assertEqual(limits['options'][k],v)
            self.assertEqual(run('spcc-inspect', '--recipe', root/'limits/recipe.txt')['report'],limits)
            baseline={p.name: p.read_bytes() for p in (root/'excluded').iterdir()}
            calibrate(root, 'excluded', ok=False)
            self.assertEqual(baseline, {p.name: p.read_bytes() for p in (root/'excluded').iterdir()})
            for name, change in [('profile.txt', lambda s: s.replace('600 1', '600 -1')),
                                 ('profile.txt', lambda s: s+'unexpected\n'),
                                 ('catalog.txt', lambda s: s.replace('350 1 .001', '350 1 -1')),
                                 ('catalog.txt', lambda s: s.replace('"1" ', '"0" ', 1))]:
                path=root/name; old=path.read_text(); path.write_text(change(old))
                calibrate(root, 'invalid', ok=False); self.assertFalse((root/'invalid').exists()); path.write_text(old)
            source=root/'source.fits'; old=source.read_bytes(); header, planes=read(source)
            wcs={k:v for k,v in header.items() if k not in ['SIMPLE','BITPIX','NAXIS','NAXIS1','NAXIS2','NAXIS3']}
            write(source, planes[0], 360, 360, wcs)
            self.assertIn('RGB', calibrate(root, 'mono', ok=False)); self.assertFalse((root/'mono').exists())
            write(source, sum(map(list, planes), []), 360, 360, dict(wcs, NAXIS=3, NAXIS3=4, PSCOLOR="'SRGB'"))
            calibrate(root, 'display', ok=False); self.assertFalse((root/'display').exists()); source.write_bytes(old)

    def test_failed_review_is_inspectable_and_tampering_is_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d); fixture(root, 10)
            report=calibrate(root)['report']; self.assertFalse(report['fit']['valid'])
            self.assertFalse((root/'result/calibrated.fits').exists()); self.assertFalse((root/'result/after.tiff').exists())
            self.assertEqual(run('spcc-inspect','--recipe',root/'result/recipe.txt')['report'], report)
            run('spcc-export','--recipe',root/'result/recipe.txt','--output',root/'no.fits',ok=False)
            run('spcc-preview','--recipe',root/'result/recipe.txt','--output',root/'no.tiff',ok=False)
            self.assertFalse((root/'no.fits').exists())
            run('spcc-replay','--recipe',root/'result/recipe.txt','--output-dir',root/'rejected-replay')
            for file in ['source.fits', 'result/profile.txt', 'result/catalog.txt', 'result/report.json', 'result/before.tiff']:
                path=root/file; old=path.read_bytes(); path.write_bytes(old+b'changed')
                run('spcc-inspect','--recipe',root/'result/recipe.txt',ok=False)
                run('spcc-preview','--recipe',root/'result/recipe.txt','--output',root/'no.tiff',ok=False)
                run('spcc-replay','--recipe',root/'result/recipe.txt','--output-dir',root/'no',ok=False)
                self.assertFalse((root/'no').exists()); path.write_bytes(old)
            path=root/'result/recipe.txt'; old=path.read_text(); path.write_text(old.replace('8 11 15 0 20 2', '8 11 15 0 21 2'))
            self.assertNotEqual(old, path.read_text())
            run('spcc-inspect','--recipe',path,ok=False)


if __name__=='__main__': unittest.main()

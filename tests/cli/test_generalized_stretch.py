"""GHS scientific/display boundary, exact cases, provenance, preview and replay."""
import hashlib
import math
from pathlib import Path
import tempfile
import unittest
from test_channels import read,write,run

class GHS(unittest.TestCase):
    def test_curve_domains_range_replay(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);source=p/'source.fits';values=[-4+i*2 for i in range(48)]
            write(source,values,extra={'CTYPE1':"'RA---TAN'",'CTYPE2':"'DEC--TAN'",'CRPIX1':4,'CRPIX2':3,'CRVAL1':313.6,'CRVAL2':30,'CD1_1':-.001,'CD1_2':0,'CD2_1':0,'CD2_2':.001})
            sha=hashlib.sha256(source.read_bytes()).hexdigest()
            r=run('ghs-stretch','--input',source,'--output-dir',p/'result','--log-stretch',2,'--local-intensity',1)
            self.assertEqual((r['black'],r['white']),(-4,90));self.assertEqual(r['sourceDomain'],'linear')
            self.assertEqual(r['coveredPixels'],48);self.assertEqual(sum(r['afterHistogram']),48)
            header,out=read(p/'result/display.fits');self.assertEqual(header['PSCOLOR'],"'SRGB-DISPLAY'");self.assertIn('CTYPE1',header)
            D=math.expm1(2)
            for x,y in zip(values,out[0]):
                n=(x+4)/94;self.assertAlmostEqual(y,n*(1+D)/(1+D*n),delta=4e-8)
            self.assertEqual(r,run('ghs-inspect','--recipe',p/'result/recipe.txt'))
            run('ghs-replay','--recipe',p/'result/recipe.txt','--output-dir',p/'replay')
            for name in ['display.fits','report.json','recipe.txt']:
                self.assertEqual((p/'result'/name).read_bytes(),(p/'replay'/name).read_bytes())
            run('ghs-stretch','--input',p/'result/display.fits','--output-dir',p/'identity','--log-stretch',0)
            self.assertEqual(out,read(p/'identity/display.fits')[1])
            run('psf-measure','--input',p/'result/display.fits','--output-dir',p/'bad-science',ok=False)
            preview=run('review-preview','--input',p/'result/display.fits','--output',p/'review.tiff')
            self.assertFalse(preview['stretched'])
            self.assertEqual(preview['appliedMode'], 'saved')
            run('ghs-stretch','--input',p/'review.tiff','--output-dir',p/'review-check','--log-stretch',0)
            _,review=read(p/'review-check/display.fits')
            for actual,expected in zip(review[0],out[0]):self.assertAlmostEqual(actual,expected,delta=2/65535)
            self.assertEqual(sha,hashlib.sha256(source.read_bytes()).hexdigest())

    def test_fits_preview_removes_additive_cast_only_from_display(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            sky = [0.1 + i * 0.0001 for i in range(256)]
            rgb = [[v + offset for v in sky] for offset in (0.05, 0, 0.02)]
            rgb[0][-1] += 0.08
            source = p / 'cast.fits'
            write(source, sum(rgb, []), 16, 16, {'NAXIS':3, 'NAXIS3':3})
            original = source.read_bytes()
            for mode in ('neutral', 'auto', 'linear'):
                preview = p / (mode + '.tiff')
                result = run('review-preview', '--input', source, '--output', preview, '--fits-preview', mode)
                self.assertEqual(result['appliedMode'], mode)
                self.assertEqual(result['renderVersion'], 2)
                self.assertFalse(result['hasIncompleteCoverage'])
                self.assertNotIn('coverageCrop', result)
                run('ghs-stretch', '--input', preview, '--output-dir', p/mode, '--log-stretch', 0)
                _, planes = read(p/mode/'display.fits')
                red, green, blue = [plane[128] for plane in planes[:3]]
                if mode == 'neutral':
                    self.assertAlmostEqual(red, green, delta=1/255)
                    self.assertAlmostEqual(blue, green, delta=1/255)
                    self.assertGreater(planes[0][-1], planes[1][-1])
                else:
                    self.assertGreater(red, green)
            self.assertEqual(source.read_bytes(), original)

    def test_review_preview_full_coverage_trim(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            source = p/'mosaic.fits'
            w, h = 40, 32
            sky = [.03 + .4 * i / (w*h) for i in range(w*h)]
            alpha = [1 if 5 <= x < 34 and 3 <= y < 29 else .8 for y in range(h) for x in range(w)]
            write(source, sky*3 + alpha, w, h, {'NAXIS':3, 'NAXIS3':4})
            original = source.read_bytes()
            info, planes = {}, {}
            for label, options in [('full', []), ('trim', ['--trim-coverage', 'full'])]:
                output = p/(label+'.tiff')
                info[label] = run('review-preview', '--input', source, '--output', output,
                                  '--fits-preview', 'neutral', '--preview-depth', '16', *options)
                self.assertTrue(info[label]['hasIncompleteCoverage'])
                run('ghs-stretch', '--input', output, '--output-dir', p/label, '--log-stretch', 0)
                header, planes[label] = read(p/label/'display.fits')
                self.assertEqual((int(header['NAXIS1']), int(header['NAXIS2'])),
                                 (info[label]['width'], info[label]['height']))
            self.assertEqual(source.read_bytes(), original)
            self.assertNotIn('coverageCrop', info['full'])
            self.assertEqual((info['full']['width'], info['full']['height']), (w, h))
            self.assertEqual(info['trim']['coverageCrop'], dict(x=5, y=3, width=29, height=26))
            self.assertEqual((info['trim']['width'], info['trim']['height']), (29, 26))
            for full, trimmed in zip(planes['full'], planes['trim']):
                self.assertEqual(trimmed, tuple(full[y*w+x] for y in range(3,29) for x in range(5,34)))
            for covered in (0, 15):
                invalid = p/f'strip-{covered}.fits'
                write(invalid, sky*3 + ([1]*covered + [0]*(w-covered))*h, w, h, {'NAXIS':3, 'NAXIS3':4})
                error = run('review-preview', '--input', invalid, '--output', p/'bad.tiff',
                            '--fits-preview', 'neutral', '--trim-coverage', 'full', ok=False)
                self.assertIn('CoverageInsufficient', error)
                self.assertFalse((p/'bad.tiff').exists())

    def test_neutral_preview_tracks_spatial_cast_and_preserves_emission(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            n = 192
            rgb = [[], [], []]
            for y in range(n):
                for x in range(n):
                    sky = .13 + .01 * (x/n)**2 + .0005 * ((x*7+y*3) % 11)
                    nebula = .08 if (x-96)**2+(y-96)**2 < 22**2 else 0
                    rgb[0].append(sky + .04*y/n + nebula)
                    rgb[1].append(sky)
                    rgb[2].append(sky + .03*(1-x/n))
            source = p/'gradient.fits'
            write(source, sum(rgb, []), n, n, {'NAXIS':3, 'NAXIS3':3})
            original = source.read_bytes()
            for depth in (8, 16):
                preview = p/f'preview-{depth}.tiff'
                run('review-preview', '--input', source, '--output', preview,
                    '--fits-preview', 'neutral', '--preview-depth', depth)
                out = p/str(depth)
                run('ghs-stretch', '--input', preview, '--output-dir', out, '--log-stretch', 0)
                _, planes = read(out/'display.fits')
                for x in (18, 170):
                    for y in (18, 170):
                        color = [plane[y*n+x] for plane in planes[:3]]
                        self.assertLess(max(color)-min(color), .025)
                center = 96*n+96
                self.assertGreater(planes[0][center], planes[1][center]+.05)
            self.assertEqual(source.read_bytes(), original)

    def test_stellar_preview_on_partial_mosaic(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            n = 256
            planes = [[.05 + ((i*7) % 17)*.00001 for i in range(n*n)] for _ in range(3)]
            for y in range(n):
                for x in range(n):
                    if x < 6:
                        for plane in planes:
                            plane[y*n+x] = float('nan')
                    if 121 < x < 134:
                        planes[0][y*n+x] += .02  # extended red filament
            for cy in range(24, 249, 32):
                for cx in range(24, 249, 32):
                    if abs(cx-128)<20:
                        continue
                    for c, (shift, gain) in enumerate([(-.32, 1.3), (0, 1), (.16, .9)]):
                        if cx == 24 and c == 0:
                            gain *= 2 if cy == 24 else .5
                        for y in range(cy-7, cy+8):
                            for x in range(cx-7, cx+8):
                                planes[c][y*n+x] += .08*gain*math.exp(-((x-cx-shift)**2+(y-cy)**2)/3)
            # Broad neutral source through the same channel response as
            # the reference stars, plus a compact brighter warm nucleus.
            for y in range(108,149):
                for x in range(50,79):
                    core = .32*math.exp(-((x-64)**2+(y-128)**2)/12)
                    for c, gain in enumerate((1.3, 1, .9)):
                        planes[c][y*n+x] += gain*(.025+core*(1.45 if c==0 else 1))
            planes[1][-1] = .9
            source = p/'stars.fits'
            write(source, sum(planes, []), n, n, {'NAXIS':3, 'NAXIS3':3})
            original = source.read_bytes()
            preview = p/'stars.tiff'
            info = run('review-preview', '--input', source, '--output', preview, '--fits-preview', 'neutral')
            self.assertGreaterEqual(info['stellarReferences'], 30)
            self.assertAlmostEqual(info['redShift'][0], -.32, delta=.05)
            self.assertAlmostEqual(info['blueShift'][0], .16, delta=.05)
            self.assertAlmostEqual(info['stellarGains'][0], 1/1.3, delta=.04)
            run('ghs-stretch', '--input', preview, '--output-dir', p/'out', '--log-stretch', 0)
            _, display = read(p/'out/display.fits')
            def contrast(x, y):
                return display[0][y*n+x]-display[1][y*n+x]
            self.assertGreater(contrast(128,128), .05)
            self.assertGreater(contrast(27,24), contrast(27,56))
            neutral = [plane[128*n+52] for plane in display[:3]]
            self.assertLess(max(neutral)-min(neutral), .02)
            peak = 128*n+64
            self.assertGreater(display[0][peak], display[1][peak])
            self.assertLess(display[0][peak], 1)
            self.assertGreater(display[0][peak], display[0][peak+4])
            self.assertEqual(display[3][0], 0)
            self.assertEqual(source.read_bytes(), original)

    def test_neutral_preview_stability_across_units_coverage_and_star_counts(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            def render(label, count, padding=0, scale=1, mixed=False):
                n = 192
                side = n+2*padding
                planes = [[float('nan')]*(side*side) for _ in range(3)]
                for y in range(n):
                    for x in range(n):
                        i = (y+padding)*side+x+padding
                        sky = .1+.01*x/n+.00003*((x*13+y*17)%19)
                        for c, offset in enumerate((.01, 0, .015)):
                            planes[c][i] = scale*(sky+offset)
                # Interleave four quadrants to isolate the effect of adding
                # a single reference from a change in spatial support.
                for j in range(count):
                    x = 14+24*((j//4)%4)+96*(j%2)
                    y = 14+24*(j//16)+96*((j//2)%2)
                    red = (.6 if x<96 else 1.8) if mixed else 1.35
                    for dy in range(-6,7):
                        for dx in range(-6,7):
                            i = (y+padding+dy)*side+x+padding+dx
                            for c,gain in enumerate((red,1,.85)):
                                planes[c][i] += scale*.15*gain*math.exp(-(dx*dx+dy*dy)/3)
                source = p/(label+'.fits')
                write(source, sum(planes, []), side, side, {'NAXIS':3, 'NAXIS3':3})
                dest = p/(label+'.tiff')
                info = run('review-preview','--input',source,'--output',dest,'--fits-preview','neutral')
                run('ghs-stretch','--input',dest,'--output-dir',p/label,'--log-stretch',0)
                _, pixels = read(p/label/'display.fits')
                return info, [v[(y+padding)*side+x+padding] for v in pixels[:3]
                              for y in range(n) for x in range(n)]
            base, rgb = render('base', 56)
            padded, inset = render('padded', 56, padding=29)
            self.assertEqual(base['stellarGains'], padded['stellarGains'])
            self.assertEqual(rgb, inset)
            adu, encoded = render('adu', 56, scale=65535)
            self.assertLess(max(abs(x-y) for x,y in zip(rgb,encoded)), .025)
            self.assertGreater(base['colorConfidence'], .95)
            conflict, _ = render('conflict', 56, mixed=True)
            self.assertEqual(conflict['stellarGains'], [1,1,1])
            self.assertEqual(conflict['colorConfidence'], 0)
            sparse, _ = render('sparse', 9)
            self.assertEqual(sparse['stellarGains'], [1,1,1])
            below, _ = render('below', 23)
            above, _ = render('above', 24)
            self.assertLess(abs(above['stellarGains'][0]-below['stellarGains'][0]), .02)
            self.assertGreater(above['colorConfidence'], below['colorConfidence'])

    def test_coverage_preview_and_clipping(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);values=[i/47 for i in range(48)];values[10]=float('nan')
            write(p/'mono.fits',values)
            full=run('ghs-stretch','--input',p/'mono.fits','--output-dir',p/'full','--black',.1,'--white',.9)
            preview=run('ghs-stretch','--input',p/'mono.fits','--output-dir',p/'preview','--black',.1,'--white',.9,'--preview-width',4)
            self.assertEqual(full['afterHistogram'],preview['afterHistogram']);self.assertEqual(full['curve'],preview['curve'])
            self.assertEqual((full['coveredPixels'],full['belowBlack'],full['aboveWhite']),(47,5,5))
            self.assertFalse((p/'preview/display.fits').exists());self.assertTrue((p/'preview/after.tiff').exists())
            _,out=read(p/'full/display.fits');self.assertEqual(out[3][10],0)
            for plane in out:self.assertTrue(all(math.isfinite(v) and 0<=v<=1 for v in plane))
            display=run('ghs-stretch','--input',p/'full/developed.tiff','--output-dir',p/'display','--log-stretch',0)
            self.assertEqual(display['sourceDomain'],'display-srgb');self.assertEqual((display['black'],display['white']),(0,1))

    def test_inverse_chain_prefix_and_legacy_recipe(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);source=p/'source.fits';values=[i/47 for i in range(48)];write(source,values)
            first=run('ghs-stretch','--input',source,'--output-dir',p/'first','--log-stretch',2,'--mode','independent')
            second=run('ghs-stretch','--input',source,'--chain-recipe',p/'first/recipe.txt','--output-dir',p/'second','--log-stretch',2,'--mode','independent','--inverse','on')
            self.assertEqual(second['stepCount'],2);self.assertTrue(second['inverse'])
            for actual,expected in zip(read(p/'second/display.fits')[1][0],values):self.assertAlmostEqual(actual,expected,delta=4e-7)
            run('ghs-replay','--recipe',p/'second/recipe.txt','--output-dir',p/'replay')
            self.assertEqual((p/'second/display.fits').read_bytes(),(p/'replay/display.fits').read_bytes())
            replaced=run('ghs-stretch','--input',source,'--chain-recipe',p/'second/recipe.txt','--chain-prefix-only','on','--output-dir',p/'replaced','--log-stretch',0)
            self.assertEqual(replaced['stepCount'],2)
            self.assertEqual(read(p/'first/display.fits')[1],read(p/'replaced/display.fits')[1])
            # A monochrome HSV saturation step must leave normalized values unchanged.
            saturation=run('ghs-stretch','--input',source,'--output-dir',p/'sat','--mode','saturation')
            self.assertTrue(saturation['saturation']);self.assertFalse(saturation['luminance'])
            for actual,expected in zip(read(p/'sat/display.fits')[1][0],values):self.assertAlmostEqual(actual,expected,delta=4e-8)
            # Old one-step recipes remain readable/replayable, with no inferred new flags.
            lines=(p/'first/recipe.txt').read_text().splitlines()
            legacy=['PhotonStack-GHS-1',lines[1],' '.join(lines[3].split()[:-1])+' 0',*lines[4:]]
            (p/'first/legacy.txt').write_text('\n'.join(legacy)+'\n')
            run('ghs-replay','--recipe',p/'first/legacy.txt','--output-dir',p/'legacy')
            self.assertEqual(read(p/'first/display.fits')[1],read(p/'legacy/display.fits')[1])
            write(p/'other.fits',[1+i/47 for i in range(48)])
            run('ghs-stretch','--input',p/'other.fits','--chain-recipe',p/'first/recipe.txt','--output-dir',p/'wrong',ok=False)
            self.assertFalse((p/'wrong').exists())

    def test_guards_and_tampering(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);source=p/'source.fits';write(source,[i/47 for i in range(48)])
            for args in [('--log-stretch','nan'),('--log-stretch','11'),('--local-intensity','-6'),('--symmetry','1.1'),('--shadow-protection','.1'),('--white','1'),('--black','2','--white','1'),('--preview-width','1.5'),('--expected-sha','bad'),('--mode','rgb'),('--input',str(source))]:
                run('ghs-stretch','--input',source,'--output-dir',p/'bad',*args,ok=False);self.assertFalse((p/'bad').exists())
            run('ghs-stretch','--input',source,'--output-dir',p/'result')
            run('ghs-stretch','--input',source,'--output-dir',p/'result',ok=False)
            file=p/'result/report.json';saved=file.read_bytes();file.write_bytes(saved+b'bad')
            run('ghs-inspect','--recipe',p/'result/recipe.txt',ok=False);file.write_bytes(saved)
            source.write_bytes(source.read_bytes()+b'changed')
            run('ghs-replay','--recipe',p/'result/recipe.txt','--output-dir',p/'bad',ok=False);self.assertFalse((p/'bad').exists())
            write(source,[.3]*48);run('ghs-stretch','--input',source,'--output-dir',p/'bad',ok=False)
            write(source,[.3]*48,extra={'BAYERPAT':"'RGGB'"});run('ghs-stretch','--input',source,'--output-dir',p/'bad',ok=False)
            write(source,[.3]*48,extra={'PSCOLOR':"'unknown'"});run('ghs-stretch','--input',source,'--output-dir',p/'bad',ok=False)

if __name__=='__main__':unittest.main()

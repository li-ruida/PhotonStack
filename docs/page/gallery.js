const fields = {
  m31: {
    selected: 654, captured: 711, seconds: 60, size: '1923 × 2404',
    singleFrame: 274, detailY: '73%',
    en: {
      title: 'M31 · Andromeda Galaxy',
      workspace: 'The core and dust lanes are shown at 100% with the Curves panel open.',
      detail: 'Follow the dust lanes out from the bright core and compare the foreground stars.'
    },
    zh: {
      title: 'M31 · 仙女座星系',
      workspace: '以 100% 显示星系核心与尘带，右侧为曲线和直方图。',
      detail: '比较暖色核心外的尘带边缘和前景星点。'
    }
  },
  helix: {
    selected: 329, captured: 359, seconds: 30, size: '900 × 900',
    singleFrame: 203, detailY: '50%',
    en: {
      title: 'NGC 7293 · Helix Nebula',
      workspace: 'The image fits the window with the Basic panel open.',
      detail: 'Compare the texture inside the red ring and the grain in the surrounding sky.'
    },
    zh: {
      title: 'NGC 7293 · 螺旋星云',
      workspace: '画面适应窗口大小，右侧为基础调整面板。',
      detail: '比较红色亮环内的细纹和周围暗空的颗粒。'
    }
  },
  mosaic: {
    selected: 133, captured: 144, seconds: 60, size: '3703 × 3655',
    singleFrame: 101, detailY: '59%',
    west: { selected: 101, captured: 112 },
    en: {
      title: 'Veil Nebula · Two-panel mosaic',
      workspace: 'Inspect the filaments and dense star field with the Detail panel open.',
      detail: 'This crop shows the Eastern Veil, outside the overlap.'
    },
    zh: {
      title: '面纱星云 · 双幅拼接',
      workspace: '在细节面板检查星云弧线与密集星场。',
      detail: '对比区域位于东面纱，避开了两幅的重叠区。'
    }
  },
  milkyway: {
    selected: 77, captured: 134, seconds: 25, format: 'NEF', size: '4783 × 3604',
    singleFrame: 54, detailY: '47%',
    en: {
      title: 'Milky Way · Shexian',
      workspace: 'The Advanced panel shows the development tools for this wide field.',
      detail: 'Compare the dark lanes and dense star fields near the galactic center.'
    },
    zh: {
      title: '歙县银河 · 广角星野',
      workspace: '在高级面板查看显影工具，放大检查银心与暗带。',
      detail: '比较银心附近的暗带和密集星点。'
    }
  }
};

const languageLinks = [...document.querySelectorAll('[data-lang]')];
const preference = 'photonstack.site.language';
let language;

function preferredLanguage() {
  const query = new URLSearchParams(location.search).get('lang');
  if (query === 'zh' || query === 'en') return query;
  try {
    const saved = localStorage.getItem(preference);
    if (saved === 'zh' || saved === 'en') return saved;
  } catch { /* Storage may be disabled. The language link still works. */ }
  return /^zh(?:[-_]|$)/i.test(navigator.language || navigator.languages?.[0] || '') ? 'zh' : 'en';
}

function text(en, zh) {
  return language === 'zh' ? zh : en;
}

// The English HTML doubles as the no-script version.
const translations = [...document.querySelectorAll('[data-zh], [data-zh-label]')].map(element => {
  const key = element.hasAttribute('data-zh-label') ? 'aria-label' : element.tagName === 'META' ? 'content' : null;
  const en = key ? element.getAttribute(key) : element.textContent;
  const zh = element.dataset.zhLabel || element.dataset.zh;
  return () => {
    if (key) element.setAttribute(key, text(en, zh));
    else element.textContent = text(en, zh);
  };
});

function renderLanguage() {
  const next = preferredLanguage();
  if (next !== language) {
    language = next;
    document.documentElement.lang = text('en', 'zh-CN');
    for (const translate of translations) translate();
  }
  for (const link of languageLinks) {
    const url = new URL(location.href);
    url.searchParams.set('lang', link.dataset.lang);
    updateLink(link, link.dataset.lang === language, url);
  }
}

for (const link of languageLinks) {
  link.addEventListener('click', event => {
    if (modifiedClick(event)) return;
    event.preventDefault();
    try {
      localStorage.setItem(preference, link.dataset.lang);
    } catch { /* The URL retains this choice without storage. */ }
    history.replaceState(null, '', link.href);
    render();
  });
}

const examples = [...document.querySelectorAll('[data-workflow]')];
const steps = [...document.querySelectorAll('[data-step]')];
const plate = document.querySelector('.plate img');
const compareLink = document.querySelector('.compare-link');
const viewer = document.querySelector('#viewer');
const original = document.querySelector('#original');
const comparison = document.querySelector('#comparison');
const surface = comparison.querySelector('.compare-image');
const before = surface.querySelector('.before');
const after = surface.querySelector('.after');
const slider = surface.querySelector('input');
const divider = surface.querySelector('.divider');
const details = comparison.querySelector('.details');
const closeUps = details.querySelectorAll('.detail-image');
const controls = comparison.querySelectorAll('.controls button');
const loadStatus = surface.querySelector('.compare-status');
const retry = loadStatus.querySelector('button');
let drag = null;
let loadId = 0;
let activePair = null;
const caption = document.querySelector('#caption');

function exposureTime(seconds) {
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor(seconds / 60) % 60;
  const rest = seconds % 60;
  return [
    hours && hours + text(' h', ' 小时'),
    minutes && minutes + text(' min', ' 分'),
    rest && rest + text(' s', ' 秒')
  ].filter(Boolean).join(' ');
}

function frameSummary({ selected, captured, west, format = 'FITS' }) {
  if (west) {
    return text(
      `The mosaic combines ${selected} of ${captured} Eastern Veil frames and ${west.selected} of ${west.captured} Western Veil frames. `,
      `东面纱选取 ${selected} / ${captured} 张，西面纱选取 ${west.selected} / ${west.captured} 张，共 ${selected + west.selected} 张拼接。`
    );
  }
  return text(`${selected} of ${captured} ${format} frames stacked. `, `从 ${captured} 张 ${format} 中选出 ${selected} 张堆栈。`);
}

function updateLoadStatus() {
  loadStatus.querySelector('span').textContent = retry.hidden
    ? text('Loading both images…', '正在加载对比图…')
    : text('Could not load the comparison', '对比图加载失败');
}

function splitAt(percent) {
  percent = Math.round(Math.min(100, Math.max(0, percent)) * 100) / 100;
  slider.valueAsNumber = percent;
  surface.style.setProperty('--split', percent + '%');
  // A pane spans one quarter of the source. Keep its center under the
  // divider until the crop meets either edge of the photograph.
  const position = Math.max(0, Math.min(100, (percent - 12.5) / 0.75));
  details.style.setProperty('--detail-x', position + '%');
  divider.hidden = percent === 0 || percent === 100;
  const single = Math.round(percent);
  slider.setAttribute('aria-valuetext', text(
    `Single frame ${single}%, stack ${100 - single}%`,
    `单张占 ${single}%，堆栈成片占 ${100 - single}%`
  ));
  for (const button of controls) {
    const active = button.value === '50' ? percent > 0 && percent < 100 : button.value === slider.value;
    button.setAttribute('aria-pressed', String(active));
  }
}

// The native range handles keyboard and assistive input. Its thumb travel
// is shorter than the photo, so point directly into the image for dragging.
function moveSplit(event) {
  const { left, width } = surface.getBoundingClientRect();
  const x = event.clientX - left;
  if (width) splitAt(x <= 0 ? 0 : x >= width ? 100 : (x - drag.offset) / width * 100);
}

surface.addEventListener('pointerdown', event => {
  if (slider.disabled || drag || !event.isPrimary || event.button !== 0) return;
  const bounds = divider.getBoundingClientRect();
  drag = {
    id: event.pointerId, x: event.clientX, y: event.clientY,
    offset: event.target === divider ? event.clientX - bounds.left - bounds.width / 2 : 0,
    pending: event.pointerType === 'touch'
  };
  surface.setPointerCapture(event.pointerId);
  if (!drag.pending) {
    event.preventDefault();
    slider.focus({ preventScroll: true });
    moveSplit(event);
  }
});

surface.addEventListener('pointermove', event => {
  if (event.pointerId !== drag?.id) return;
  // Wait for a horizontal gesture before changing the split during a scroll.
  if (drag.pending) {
    const dx = Math.abs(event.clientX - drag.x);
    if (dx < 4 || dx <= Math.abs(event.clientY - drag.y)) return;
    drag.pending = false;
  }
  moveSplit(event);
});

surface.addEventListener('pointerup', event => {
  if (event.pointerId !== drag?.id) return;
  if (!drag.pending || Math.abs(event.clientY - drag.y) < 4) moveSplit(event);
  drag = null;
});

for (const type of ['pointercancel', 'lostpointercapture']) {
  surface.addEventListener(type, event => {
    if (event.pointerId === drag?.id) drag = null;
  });
}

slider.addEventListener('input', () => splitAt(slider.valueAsNumber));
for (const button of controls) {
  button.addEventListener('click', () => splitAt(Number(button.value)));
}

async function loadPair(single, stack, id) {
  details.hidden = true;
  loadStatus.hidden = false;
  retry.hidden = true;
  updateLoadStatus();
  slider.disabled = true;
  for (const button of controls) button.disabled = true;
  before.src = single;
  after.src = stack;
  try {
    // Cover both layers until this specific pair is ready, even on a cache hit.
    await Promise.all([before.decode(), after.decode()]);
  } catch {
    if (id !== loadId) return;
    retry.hidden = false;
    updateLoadStatus();
    return;
  }
  if (id !== loadId) return;
  closeUps[0].style.backgroundImage = `url("${before.src}")`;
  closeUps[1].style.backgroundImage = `url("${after.src}")`;
  details.hidden = false;
  loadStatus.hidden = true;
  slider.disabled = false;
  for (const button of controls) button.disabled = false;
}

retry.addEventListener('click', () => {
  activePair = null;
  render();
});

function linkTo(workflow, step) {
  const url = new URL(location.href);
  url.searchParams.set('workflow', workflow);
  url.searchParams.set('step', step);
  url.hash = 'process';
  return url;
}

function updateLink(link, selected, url) {
  link.href = url;
  if (selected) link.setAttribute('aria-current', 'true');
  else link.removeAttribute('aria-current');
}

function renderComparison(field, path, workflow) {
  const { seconds, selected, west, singleFrame, captured } = field;
  const { title, detail } = field[language];
  const target = west ? text('Eastern Veil', '东面纱星云') : title;
  const panels = west ? text(
    ` The Western Veil adds ${west.selected} frames for a total of ${selected + west.selected}.`,
    `西面纱另用 ${west.selected} 张，完整拼接共 ${selected + west.selected} 张。`
  ) : '';
  caption.textContent = title + text(' — ', '。') + detail + panels;
  const total = exposureTime(seconds * selected);
  controls[0].querySelector('small').textContent = text(`${seconds} s exposure`, `曝光 ${seconds} 秒`);
  const stackLabel = text(`${selected}-frame stack`, `${selected} 张堆栈`);
  controls[2].querySelector('span').textContent = stackLabel;
  controls[2].querySelector('small').textContent = text(`${total} total`, `累计 ${total}`);
  details.style.setProperty('--detail-y', field.detailY);
  document.querySelector('#stack-label').textContent = stackLabel;
  document.querySelector('#frame-source').textContent = text(
    `The single exposure is frame ${singleFrame} of ${captured} in the ${west ? 'Eastern Veil ' : ''}sequence. Both views are aligned and developed separately, so brightness can differ.`,
    `单张选自${west ? '东面纱' : '本组'} ${captured} 张原片中的第 ${singleFrame} 张，实际参与了堆栈。两图按星点对齐，分别显影，亮度可能不同。`
  );
  before.alt = text(`${target}, one ${seconds}-second exposure`, `${target}，单张曝光 ${seconds} 秒，未堆栈`);
  after.alt = text(`${target}, ${selected} frames stacked, ${total} total`, `${target}，${selected} 张堆栈，累计曝光 ${total}`);
  closeUps[0].setAttribute('aria-label', before.alt + text(', 2× detail', '，2 倍局部'));
  closeUps[1].setAttribute('aria-label', after.alt + text(', 2× detail', '，2 倍局部'));

  // Changing the language should not reload the two images or reset the divider.
  if (activePair === workflow) {
    splitAt(slider.valueAsNumber);
    updateLoadStatus();
    return;
  }
  activePair = workflow;
  splitAt(50);
  loadPair(path + 'single.webp?v=7', plate.src, ++loadId);
}

function renderImage(field, path, workspace) {
  const { title, workspace: description } = field[language];
  const src = path + (workspace ? text('workspace.webp', 'workspace-zh.webp') : 'full.jpg');
  viewer.classList.toggle('full-image', !workspace);
  viewer.href = src;
  original.href = src;
  viewer.dataset.loading = text('Loading image…', '正在加载图片…');
  let img = viewer.querySelector('img');
  if (img.getAttribute('src') !== src) {
    // A reused img can keep painting the previous language while it downloads.
    img = new Image(3232, 2000);
    viewer.setAttribute('aria-busy', 'true');
    const finish = () => {
      if (img.parentElement === viewer) viewer.removeAttribute('aria-busy');
    };
    img.onload = img.onerror = finish;
    img.src = src;
    viewer.replaceChildren(img);
  }
  img.alt = workspace
    ? text(`${title} in the PhotonStack workspace`, `PhotonStack 工作台中的${title}`)
    : text(`${title}, full composition`, `${title}完整构图`);
  original.textContent = text('Enlarge ↗', workspace ? '放大截图 ↗' : '放大成片 ↗');
  caption.textContent = frameSummary(field) + (workspace ? description : text(
    `JPEG preview of the ${field.size} pixel, 16-bit TIFF.`,
    `16 位 TIFF 成片为 ${field.size} 像素，此处为 JPEG 预览。`
  ));
}

function render() {
  renderLanguage();
  drag = null;
  const params = new URLSearchParams(location.search);
  const example = examples.find(a => a.dataset.workflow === params.get('workflow')) || examples[0];
  const workflow = example.dataset.workflow;
  const step = (steps.find(a => a.dataset.step === params.get('step')) || steps[0]).dataset.step;
  const field = fields[workflow];
  const path = 'assets/sky/' + workflow + '/';
  const { title } = field[language];

  for (const link of examples) {
    const target = link.dataset.workflow;
    updateLink(link, target === workflow, linkTo(target, step));
  }
  for (const link of steps) {
    const target = link.dataset.step;
    updateLink(link, target === step, linkTo(workflow, target));
  }

  plate.src = example.querySelector('img').src;
  plate.alt = text(`Detail of ${title}`, `${title}成片局部`);
  document.querySelector('#plate-title').textContent = title;
  document.querySelector('.full-link').href = path + 'full.jpg';
  compareLink.href = linkTo(workflow, 'finish');
  compareLink.textContent = text(`Compare 1 vs ${field.selected} frames`, `单张与 ${field.selected} 张堆栈对比`);

  const compare = step === 'finish';
  viewer.hidden = compare;
  comparison.hidden = !compare;
  original.hidden = compare;
  document.querySelector('#app-language').hidden = step !== 'workspace';
  if (compare) {
    renderComparison(field, path, workflow);
  } else {
    activePair = null;
    loadId++;
    renderImage(field, path, step === 'workspace');
  }
}

function modifiedClick(event) {
  return event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey;
}

for (const link of [...examples, ...steps, compareLink]) {
  link.addEventListener('click', event => {
    if (modifiedClick(event)) return;
    event.preventDefault();
    if (location.href !== link.href) history.pushState(null, '', link.href);
    render();
    if (link === compareLink) document.querySelector('#process').scrollIntoView();
  });
}

window.addEventListener('popstate', render);
render();

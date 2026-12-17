const fields = {
  m31: {
    title: 'M31 · 仙女座星系',
    selected: 654, captured: 711, seconds: 60,
    size: '1923 × 2404',
    workspace: '以 100% 显示星系核心与尘带，右侧为曲线和直方图。',
    detail: '比较暖色核心外的尘带边缘和前景星点。'
  },
  helix: {
    title: 'NGC 7293 · 螺旋星云',
    selected: 329, captured: 359, seconds: 30,
    size: '900 × 900',
    workspace: '画面适应窗口大小，右侧为基础调整面板。',
    detail: '比较红色亮环内的细纹和周围暗空的颗粒。'
  },
  mosaic: {
    title: '面纱星云 · 双幅拼接',
    selected: 133, captured: 144, seconds: 60,
    west: { selected: 101, captured: 112 },
    size: '3703 × 3655',
    workspace: '在细节面板检查星云弧线与密集星场。',
    detail: '对比区域位于东面纱，避开了两幅的重叠区。'
  },
  milkyway: {
    title: '歙县银河 · 广角星野',
    selected: 77, captured: 134, seconds: 25, format: 'NEF',
    size: '4783 × 3604',
    workspace: '在高级面板查看显影工具，放大检查银心与暗带。',
    detail: '比较银心附近的暗带和密集星点。'
  }
};

const examples = [...document.querySelectorAll('[data-workflow]')];
const steps = [...document.querySelectorAll('[data-step]')];
const plate = document.querySelector('.plate img');
const compareLink = document.querySelector('.compare-link');
const viewer = document.querySelector('#viewer');
const original = document.querySelector('#original');
const comparison = document.querySelector('#comparison');
const slider = comparison.querySelector('input');
const controls = comparison.querySelectorAll('button');

function exposureTime(seconds) {
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor(seconds / 60) % 60;
  const rest = seconds % 60;
  return [hours && hours + ' 小时', minutes && minutes + ' 分', rest && rest + ' 秒'].filter(Boolean).join(' ');
}

function frameSummary(field) {
  const { selected, captured, west } = field;
  if (west) {
    return `东面纱选取 ${selected} / ${captured} 张，西面纱选取 ${west.selected} / ${west.captured} 张，共 ${selected + west.selected} 张拼接`;
  }
  return `从 ${captured} 张 ${field.format || 'FITS'} 中选出 ${selected} 张堆栈`;
}

function splitAt(percent) {
  slider.value = percent;
  comparison.style.setProperty('--split', percent + '%');
  slider.setAttribute('aria-valuetext',
    `单张占 ${percent}%，堆栈成片占 ${100 - percent}%`);
  for (const button of controls) {
    const active = button.value === '50' ? percent > 0 && percent < 100 : button.value === slider.value;
    button.setAttribute('aria-pressed', String(active));
  }
}

slider.addEventListener('input', () => splitAt(slider.valueAsNumber));
for (const button of controls) {
  button.addEventListener('click', () => splitAt(Number(button.value)));
}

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

function render() {
  const params = new URLSearchParams(location.search);
  const example = examples.find(a => a.dataset.workflow === params.get('workflow')) || examples[0];
  const workflow = example.dataset.workflow;
  const step = (steps.find(a => a.dataset.step === params.get('step')) || steps[0]).dataset.step;
  const field = fields[workflow];
  const path = 'assets/sky/' + workflow + '/';
  const full = path + 'full.jpg';

  for (const link of examples) {
    const target = link.dataset.workflow;
    updateLink(link, target === workflow, linkTo(target, step));
  }
  for (const link of steps) {
    const target = link.dataset.step;
    updateLink(link, target === step, linkTo(workflow, target));
  }

  plate.src = example.querySelector('img').src;
  plate.alt = field.title + '成片局部';
  document.querySelector('#plate-title').textContent = field.title;
  document.querySelector('.full-link').href = full;
  compareLink.href = linkTo(workflow, 'finish');
  compareLink.textContent = `单张与 ${field.selected} 张堆栈对比`;

  const compare = step === 'finish';
  const workspace = step === 'workspace';
  viewer.hidden = compare;
  comparison.hidden = !compare;
  original.hidden = compare;
  const caption = document.querySelector('#caption');
  if (compare) {
    const { seconds, selected, west } = field;
    const panels = west ? `西面纱另用 ${west.selected} 张，完整拼接共 ${selected + west.selected} 张。` : '';
    caption.textContent = field.title + '。' + field.detail + panels;
    const total = exposureTime(seconds * selected);
    controls[0].querySelector('small').textContent = `曝光 ${seconds} 秒`;
    controls[2].querySelector('span').textContent = `${selected} 张堆栈`;
    controls[2].querySelector('small').textContent = `累计 ${total}`;
    const before = comparison.querySelector('.before');
    const after = comparison.querySelector('.after');
    before.src = path + 'single.webp';
    after.src = plate.src;
    const target = west ? '东面纱星云' : field.title;
    before.alt = `${target}，单张曝光 ${seconds} 秒，未堆栈`;
    after.alt = `${target}，${selected} 张堆栈，累计曝光 ${total}`;
    splitAt(50);
  } else {
    const src = workspace ? path + 'workspace.webp' : full;
    const img = viewer.querySelector('img');
    viewer.classList.toggle('full-image', !workspace);
    viewer.href = src;
    original.href = src;
    img.src = src;
    img.alt = field.title + (workspace ? '在 PhotonStack 英文工作台中的截图' : '完整构图');
    original.textContent = workspace ? '放大截图 ↗' : '放大成片 ↗';
    caption.textContent = frameSummary(field) + '。' + (workspace
      ? field.workspace
      : '16 位 TIFF 成片为 ' + field.size + ' 像素，此处为 JPEG 预览。');
  }
}

for (const link of [...examples, ...steps, compareLink]) {
  link.addEventListener('click', event => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    if (location.href !== link.href) history.pushState(null, '', link.href);
    render();
    if (link === compareLink) document.querySelector('#process').scrollIntoView();
  });
}

window.addEventListener('popstate', render);
render();

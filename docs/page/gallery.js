const fields = {
  m31: {
    title: 'M31 · 仙女座星系',
    frames: '从 711 张 FITS 中选出 654 帧叠加',
    size: '1923 × 2404',
    workspace: '以 100% 显示星系核心与尘带，右侧为曲线和直方图。',
    detail: '比较暖色核心外的尘带边缘和前景星点。'
  },
  helix: {
    title: 'NGC 7293 · 螺旋星云',
    frames: '从 359 张 FITS 中选出 329 帧叠加',
    size: '900 × 900',
    workspace: '画面适应窗口大小，右侧为基础调整面板。',
    detail: '比较红色亮环内的细纹和周围暗空的颗粒。'
  },
  mosaic: {
    title: '面纱星云 · 双幅拼接',
    frames: '两组分别选取 133 / 144 帧和 101 / 112 帧，独立叠加后拼接',
    size: '3703 × 3655',
    workspace: '在细节面板检查星云弧线与密集星场。',
    detail: '沿弧线观察红色与青色细丝之间的暗隙。右图还调整了拼接区域的背景。'
  },
  milkyway: {
    title: '歙县银河 · 广角星野',
    frames: '从 134 张 NEF 中选出 77 帧叠加',
    size: '4783 × 3604',
    workspace: '在高级面板查看显影工具，放大检查银心与暗带。',
    detail: '比较银心附近的暗带和密集星点。右图使用堆栈后直接显影的结果。',
    versions: ['提亮版', '直接显影']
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

function splitAt(percent) {
  slider.value = percent;
  comparison.style.setProperty('--split', percent + '%');
  slider.setAttribute('aria-valuetext',
    controls[0].textContent + ' ' + percent + '%，' + controls[2].textContent + ' ' + (100 - percent) + '%');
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
  const workflow = examples.some(a => a.dataset.workflow === params.get('workflow')) ? params.get('workflow') : 'm31';
  const step = steps.some(a => a.dataset.step === params.get('step')) ? params.get('step') : 'workspace';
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

  plate.src = path + 'after.webp';
  plate.alt = field.title + '成片局部';
  document.querySelector('#plate-title').textContent = field.title;
  document.querySelector('.full-link').href = full;
  compareLink.href = linkTo(workflow, 'finish');

  const compare = step === 'finish';
  const workspace = step === 'workspace';
  viewer.hidden = compare;
  comparison.hidden = !compare;
  original.hidden = compare;
  const caption = document.querySelector('#caption');
  if (compare) {
    caption.textContent = field.title + '。' + field.detail;
    const [left, right] = field.versions || ['SPCC · 保留星色', 'SPCC · 突出主体'];
    controls[0].textContent = left;
    controls[2].textContent = right;
    const before = comparison.querySelector('.before');
    const after = comparison.querySelector('.after');
    before.src = path + 'before.webp';
    after.src = plate.src;
    before.alt = field.title + '，' + left;
    after.alt = field.title + '，' + right;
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
    caption.textContent = field.frames + '。' + (workspace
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

const icons = {
  branch: '⑂', browser: '▤', chevron: '›', cloud: '☁', codex: '⌘',
  git: '◇', lock: '⌑', monitor: '▣', plus: '+', pulse: '⌁', upload: '↑', user: '◉',
};

const worktrees = {
  main: { name: 'formsy-connector', ref: 'origin/main', session: 'CX-042', url: '~/.codex/worktrees/formsy-connector/formsy-connector' },
  review: { name: 'connector-review', ref: 'review', session: 'CX-043', url: '~/.codex/worktrees/connector-review/formsy-connector' },
};

const sessions = [
  { id: 'CX-042', title: '当前会话', worktree: 'main', startup: false, bound: true, activities: [5, 7], uploads: [] },
  { id: 'CX-043', title: '评审会话', worktree: 'review', startup: true, bound: true, activities: [4], uploads: [] },
];
const state = { capture: true, account: false, project: false, worktree: 'main', node: 1 };
const target = 'FormSyAI/connector-traces-demo';
let nextBatch = 1;
const byId = (id) => document.getElementById(id);

function icon(name, className = 'icon') {
  return `<span class="${className}" data-icon="${name}" aria-hidden="true">${icons[name]}</span>`;
}

function badge(text, tone) {
  return `<span class="status badge tone-${tone}">${text}</span>`;
}

function activitiesCount(session) {
  return session.activities.reduce((total, count) => total + count, 0);
}

function activeSession() {
  return sessions.find(({ id }) => id === worktrees[state.worktree].session);
}

function pendingGroups(session) {
  const submitted = session.uploads.flatMap((batch) => batch.groups);
  return session.activities.map((count, index) => ({ count, index })).filter(({ index }) => !submitted.includes(index));
}

function stages(session) {
  const worktree = worktrees[state.worktree];
  const total = activitiesCount(session);
  const batch = session.uploads.at(-1);
  const published = batch?.status === 'git';
  const ingested = batch?.ingested;
  const verified = batch?.verified;
  return [
    {
      name: 'Codex → 本机', short: '本机', icon: 'codex',
      status: state.capture ? (total ? '采集中' : '等待首条活动') : '已暂停',
      tone: state.capture && total ? 'good' : 'muted',
      summary: total ? `${total} 条活动已保存到本机` : '等待 Codex 写出会话活动',
      title: state.capture ? '本机正在监听新活动' : '全局采集已暂停',
      description: '采集状态对所有本机 Codex 工作树生效。已有活动保存在本机，可随时选择上传。',
      evidence: [['会话', session.id], ['已保存活动', `${total} 条`], ['监听范围', '本机所有工作树']],
      action: '模拟新增一轮', run: addActivity,
    },
    {
      name: '工作树 → 项目', short: '项目', icon: 'branch',
      status: state.project ? (session.bound ? '已绑定' : '待会话绑定') : '待绑定',
      tone: state.project && session.bound ? 'good' : 'warn',
      summary: state.project ? '已匹配 FormSy Connector 示例项目' : 'Git 已识别，FormSy 项目待关联',
      title: state.project ? '工作树已关联项目' : '关联 FormSy 项目',
      description: state.project ? '新对话启动后核对 SessionStart 与实际工作目录。' : '选择该 Git 仓库对应的 FormSy 项目，关联后可单独决定何时上传活动。',
      evidence: [['Git 仓库', 'FormSyAI/formsy-connector'], ['工作树', worktree.name], ['会话绑定', session.bound ? (session.startup ? '已核验 SessionStart' : '已手动绑定') : '等待采集与绑定'], ['项目', state.project ? 'FormSy Connector 示例项目' : '未关联']],
      action: state.project ? '新开对话验证' : '绑定 FormSy 项目',
      run: state.project ? newChatDialog : () => bindProjectDialog(),
    },
    {
      name: '会话 → 上传授权', short: '授权', icon: 'lock',
      status: batch ? '已授权所选活动' : '待授权', tone: batch ? 'good' : 'muted',
      summary: batch ? `已确认本批 ${batch.count} 条活动` : '已有活动可在需要时选择上传',
      title: '上传已有采集',
      description: '先选活动，再确认目标。上传所选历史活动与全局采集开关独立。',
      evidence: [['FormSy 账号', state.account ? '演示账号已登录' : '尚未授权登录'], ['本地活动', `${total} 条`], ['可选未上传', `${pendingGroups(session).reduce((sum, group) => sum + group.count, 0)} 条`]],
      action: '选择要上传的活动', run: openUpload,
    },
    {
      name: 'CLI → GitHub', short: 'GitHub', icon: 'git',
      status: published ? 'Git 已确认' : batch ? '上传中' : '待上传',
      tone: published ? 'good' : batch ? 'wait' : 'muted',
      summary: published ? `远端提交 ${batch.oid}` : '等待上传所选批次并取得 Git 回执',
      title: 'Git 发布回执',
      description: '回执记录远端 Git 流提交。对应的 Server 入库状态可在下一段核对。',
      evidence: [['Trace 目标', batch ? target : '待确认'], ['Git 提交', published ? batch.oid : '等待远端回执'], ['批次活动', batch ? `${batch.count} 条` : '尚无上传批次']],
      action: published ? '核对 Server 回执' : batch ? '' : '选择要上传的活动',
      run: published ? () => selectStage(4) : openUpload,
    },
    {
      name: 'GitHub → Server', short: 'Server', icon: 'cloud',
      status: ingested ? '已入库' : published ? '待查入库' : '等待 Git 回执',
      tone: ingested ? 'good' : published ? 'wait' : 'muted',
      summary: ingested ? '会话和 Git 提交均与回执匹配' : '查询同一会话及同一 Git 提交',
      title: '核对入库回执',
      description: '按项目、连接、会话与 Git 提交检查正式站是否已经入库。',
      evidence: [['连接', state.project ? 'Connector Trace · 示例' : '待绑定项目'], ['会话', session.id], ['Git 提交', published ? batch.oid : '等待上一步'], ['入库回执', ingested ? '已匹配' : '尚未核验']],
      action: published && !ingested ? '查询入库回执' : ingested ? '前往 Web 核对' : '',
      run: ingested ? () => selectStage(5) : confirmIngestion,
    },
    {
      name: 'Server → Web', short: 'Web', icon: 'browser',
      status: verified ? '已核验' : ingested ? '待 Web 核验' : '等待入库',
      tone: verified ? 'good' : ingested ? 'wait' : 'muted',
      summary: verified ? '所选活动已出现在同一 Web 会话' : '在 Web 会话内核对最新消息',
      title: '核对 Web 会话',
      description: '使用有项目权限的账号查看同一会话，确认上传的活动可见。',
      evidence: [['会话', session.id], ['入库状态', ingested ? '已入库' : '等待入库'], ['Web 可见性', verified ? '所选活动可见' : '尚未核验']],
      action: ingested ? '打开 Web 会话预览' : '', run: previewWeb,
    },
  ];
}

function render() {
  const session = activeSession();
  const worktree = worktrees[state.worktree];
  const chain = stages(session);
  const detail = chain[state.node];
  const ready = chain.filter((stage) => stage.tone === 'good').length;

  for (const button of document.querySelectorAll('[data-worktree]')) {
    const selected = button.dataset.worktree === state.worktree;
    button.classList.toggle('is-selected', selected);
    button.setAttribute('aria-pressed', selected);
  }
  byId('login-label').textContent = state.account ? 'FormSy 已登录' : '登录 FormSy';
  byId('machine-status').textContent = state.capture ? '全局采集运行中' : '全局采集已暂停';
  byId('hero-description').textContent = `${worktree.name}  /  ${worktree.ref}  ·  ${activitiesCount(session)} 条本地活动`;
  byId('capture-status').textContent = state.capture ? '运行中' : '已暂停';
  byId('capture-status').className = `capture-status status badge tone-${state.capture ? 'good' : 'muted'}`;
  byId('capture-switch').setAttribute('aria-checked', state.capture);
  byId('chain-summary').textContent = `${ready} / 6 段就绪 · ${session.id}`;
  const options = sessions.filter((candidate) => candidate.worktree === state.worktree);
  byId('session-select').innerHTML = options.map(({ id, title }) => `<option value="${id}">${title}</option>`).join('');
  byId('session-select').value = session.id;

  byId('mini-chain').innerHTML = chain.map((stage, index) => `
    <button class="mini-node tone-${stage.tone}" type="button" data-stage="${index}" aria-label="${stage.name}，${stage.status}" aria-pressed="${state.node === index}">
      ${icon(stage.icon)}<span>${stage.short}</span>
    </button>`).join('');

  byId('chain-list').innerHTML = chain.map((stage, index) => `
    <li class="chain-item">
      <button class="chain-row${state.node === index ? ' is-selected' : ''}" type="button" data-stage="${index}" aria-pressed="${state.node === index}">
        ${icon(stage.icon, `chain-icon icon tone-${stage.tone}`)}
        <span class="chain-copy"><strong>${stage.name}</strong><small>${stage.summary}</small></span>
        ${badge(stage.status, stage.tone)}<span class="chain-arrow" aria-hidden="true">›</span>
      </button>
    </li>`).join('');

  byId('detail').innerHTML = `
    <div class="detail-body">
      <div class="detail-status">${icon(detail.icon, `detail-icon icon tone-${detail.tone}`)}${badge(detail.status, detail.tone)}</div>
      <h3>${detail.title}</h3><p>${detail.description}</p>
      <dl class="evidence-list">${detail.evidence.map(([label, value]) => `<div class="evidence-row"><dt>${label}</dt><dd>${value}</dd></div>`).join('')}</dl>
      ${detail.action ? `<button class="button primary detail-action" type="button" id="detail-action">${detail.action}<span aria-hidden="true">→</span></button>` : ''}
    </div>`;
  byId('detail-action')?.addEventListener('click', detail.run);
}

function selectStage(index, focusWithin) {
  state.node = index;
  render();
  focusWithin?.querySelector(`[data-stage="${index}"]`)?.focus({ preventScroll: true });
}

let toastTimeout;
function notify(message) {
  const toast = byId('toast');
  toast.textContent = message;
  toast.hidden = false;
  clearTimeout(toastTimeout);
  toastTimeout = setTimeout(() => { toast.hidden = true; }, 3400);
}

function dialog(title, content, label, confirm, cancelLabel = '取消') {
  const modal = byId('dialog');
  const body = byId('dialog-content');
  byId('dialog-title').textContent = title;
  body.onchange = null;
  body.innerHTML = content;
  byId('dialog-actions').innerHTML = `
    <button class="button ghost" id="cancel-dialog" type="button">${cancelLabel}</button>
    <button class="button primary" id="confirm-dialog" type="button">${label}</button>`;
  byId('cancel-dialog').onclick = () => modal.close();
  byId('confirm-dialog').onclick = confirm;
  if (!modal.open) modal.showModal();
  byId('confirm-dialog').focus();
}

function loginDialog(next) {
  const title = state.account ? 'FormSy 账号' : '登录 FormSy';
  if (state.account) {
    dialog(title, '<p>演示账号已登录 FormSy 正式站。</p>', '完成', () => byId('dialog').close(), '返回');
    return;
  }
  dialog(title, '<p>正式应用会打开浏览器，由你确认设备授权后返回 Connector。</p><div class="callout">服务器 · FormSy 正式站</div>', '模拟授权成功', () => {
    byId('dialog').close();
    state.account = true;
    render();
    notify('FormSy 演示账号已授权');
    next?.();
  });
}

function bindProjectDialog(next) {
  if (!state.account) {
    loginDialog(() => bindProjectDialog(next));
    return;
  }
  dialog('绑定 FormSy 项目', `
    <p>已找到与 FormSyAI/formsy-connector 匹配的演示项目。</p>
    <label class="form-field">项目<select><option>FormSy Connector 示例项目</option></select></label>
    <div class="callout">连接 · Connector Trace（示例）</div>`, '确认绑定', () => {
    byId('dialog').close();
    state.project = true;
    selectStage(1);
    notify('项目已绑定，现有采集仍保存在本机');
    next?.();
  });
}

function newChatDialog() {
  const key = state.worktree;
  const worktree = worktrees[key];
  dialog('新建 Codex 对话', `
    <p>从当前工作树打开 Codex。新对话启动后，通过 SessionStart 核对实际工作目录。</p>
    <div class="callout"><strong>${worktree.name}</strong><small>${worktree.url}</small></div>`, '模拟启动对话', () => {
    byId('dialog').close();
    const session = {
      id: `CX-${String(42 + sessions.length).padStart(3, '0')}`,
      title: `新会话 ${sessions.length - 1}`,
      worktree: key,
      startup: state.capture,
      bound: state.capture,
      activities: state.capture ? [2] : [],
      uploads: [],
    };
    sessions.push(session);
    worktree.session = session.id;
    selectStage(1);
    notify(state.capture ? '已模拟 SessionStart，当前会话已绑定' : '新对话已打开，全局采集处于暂停状态');
  });
}

function addActivity() {
  if (!state.capture) {
    notify('全局采集已暂停，原有活动仍保存在本机');
    return;
  }
  const session = activeSession();
  session.activities.push(2);
  session.bound = true;
  render();
  notify('已采集 2 条新活动');
}

function openUpload() {
  const session = activeSession();
  const available = pendingGroups(session);
  if (!available.length) {
    notify('当前会话没有可选的未上传活动');
    return;
  }
  if (!state.account) {
    loginDialog(openUpload);
    return;
  }
  if (!state.project) {
    bindProjectDialog(openUpload);
    return;
  }
  dialog('上传已有采集', `
    <p>选择会话 ${session.id} 中要补传的活动。</p>
    <fieldset class="activity-options"><legend>活动范围</legend>
      ${available.map(({ index, count }) => `<label class="activity-option"><input type="checkbox" name="group" value="${index}" checked><span>第 ${index + 1} 轮对话</span><small>${count} 条活动</small></label>`).join('')}
    </fieldset>
    <div class="callout"><strong>上传目标 · ${target}</strong><small>私有 Trace 仓库 · 演示</small></div>`, '授权并上传所选', () => {
    const groups = selectedGroups();
    if (!groups.length) return;
    const batch = {
      groups,
      count: groups.reduce((sum, index) => sum + session.activities[index], 0),
      status: 'queued',
      oid: `a671f${(nextBatch++).toString(16).padStart(2, '0')}`,
    };
    session.uploads.push(batch);
    byId('dialog').close();
    selectStage(3);
    notify(`已将 ${batch.count} 条活动加入演示上传队列`);
    setTimeout(() => {
      batch.status = 'git';
      render();
      notify('已取得演示 Git 提交回执');
    }, 850);
  });
  const content = byId('dialog-content');
  content.onchange = () => { byId('confirm-dialog').disabled = !selectedGroups().length; };
}

function selectedGroups() {
  return Array.from(byId('dialog-content').querySelectorAll('input[name="group"]:checked'), (checkbox) => Number(checkbox.value));
}

function confirmIngestion() {
  const batch = activeSession().uploads.at(-1);
  batch.ingested = true;
  render();
  notify(`已匹配 Server 入库回执 ${batch.oid}`);
}

function previewWeb() {
  const session = activeSession();
  const batch = session.uploads.at(-1);
  dialog(`Web 会话 · ${session.id}`, `
    <p>FormSy Connector 示例项目 · Git 提交 ${batch.oid}</p>
    <div class="callout"><strong>同一会话内已显示 ${batch.count} 条上传活动</strong><small>核验标记 ${session.id}-${batch.oid}</small></div>
    <ul class="activity-options">${batch.groups.map((index) => `<li class="activity-option"><span>第 ${index + 1} 轮对话</span><small>${session.activities[index]} 条活动</small></li>`).join('')}</ul>`, '确认消息可见', () => {
    byId('dialog').close();
    batch.verified = true;
    render();
    notify('Web 展示已通过演示核验');
  });
}

for (const element of document.querySelectorAll('.icon[data-icon]')) element.textContent = icons[element.dataset.icon];
for (const item of document.querySelectorAll('[data-worktree]')) {
  item.addEventListener('click', () => {
    state.worktree = item.dataset.worktree;
    selectStage(1);
  });
}
for (const id of ['mini-chain', 'chain-list']) {
  const container = byId(id);
  container.addEventListener('click', (event) => {
    const button = event.target.closest('[data-stage]');
    if (button) selectStage(Number(button.dataset.stage), container);
  });
}
byId('session-select').addEventListener('change', (event) => {
  worktrees[state.worktree].session = event.target.value;
  render();
});
byId('capture-switch').addEventListener('click', () => {
  state.capture = !state.capture;
  render();
  notify(state.capture ? '已恢复本机全局采集' : '已暂停本机全局采集，已有活动可随时上传');
});
byId('login').addEventListener('click', () => loginDialog());
byId('upload').addEventListener('click', openUpload);
byId('new-chat').addEventListener('click', newChatDialog);
byId('close-dialog').addEventListener('click', () => byId('dialog').close());
render();

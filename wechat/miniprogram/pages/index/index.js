const { createBoard } = require('../../lib/quoteBoard');
const { createOptionChain } = require('../../lib/optionChain');

function percentWidths(columns) {
  const total = columns.reduce((sum, column) => sum + column.width, 0) || 1;
  return columns.map(column => Math.round(column.width / total * 10000) / 100);
}

function renderCell(cell, width, align, key) {
  return {
    key,
    text: cell.text,
    tone: cell.tone,
    strong: !!cell.strong,
    small: !!cell.small,
    badge: !!cell.badge,
    dot: !!cell.dot,
    note: cell.note || '',
    noteTone: cell.noteTone || 'warn',
    width: Math.round(width * 100) / 100,
    align
  };
}

// 把 section 折算成可直接渲染的视图：列宽按比例、组头按 span 合并列宽
function buildView(section) {
  const widths = percentWidths(section.columns);
  const columns = section.columns.map((column, index) => ({
    title: column.title,
    width: widths[index],
    align: index === 0 ? 'left' : 'right'
  }));

  const groups = section.groups.map(group => {
    const cells = [];
    let index = 1;
    for (const cell of group.cells) {
      const span = Math.max(1, cell.span || 1);
      const end = Math.min(widths.length, index + span);
      let width = 0;
      for (let i = index; i < end; i++) width += widths[i];
      index = end;
      cells.push(renderCell(cell, width, 'right', group.id + '-head-' + cells.length));
    }
    return {
      id: group.id,
      name: group.name,
      subtitle: group.subtitle || '',
      cells,
      rows: group.rows.map(row => ({
        id: row.id,
        cells: row.cells.map((cell, i) => renderCell(cell, widths[i], i === 0 ? 'left' : 'right', row.id + '-' + i))
      }))
    };
  });

  return { columns, restColumns: columns.slice(1), groups };
}

Page({
  data: {
    topInset: 0,
    tabs: [],
    activeTitle: '',
    columns: [],
    restColumns: [],
    groups: [],
    statusText: '连接中',
    statusLevel: 'idle',
    emptyText: '正在读取行情…',
    manualRefresh: false,
    modal: '',
    facets: [],
    facetWarning: false,
    detailTitle: '',
    detailItems: [],
    detailHeight: 0
  },

  onLoad() {
    const storage = {
      get: key => wx.getStorageSync(key),
      set: (key, value) => wx.setStorageSync(key, value)
    };
    this._engine = getApp().getEngine();
    this._board = createBoard({
      engine: this._engine,
      chain: createOptionChain(wx),
      storage
    });
    this._activeId = 'futures';
    this._sections = this._board.sections();

    // 标题栏要避开小程序胶囊按钮
    const capsule = typeof wx.getMenuButtonBoundingClientRect === 'function'
      ? wx.getMenuButtonBoundingClientRect() : null;
    const windowInfo = typeof wx.getWindowInfo === 'function' ? wx.getWindowInfo() : wx.getSystemInfoSync();
    const topInset = capsule && capsule.bottom > 0 ? capsule.bottom + 4 : (windowInfo.statusBarHeight || 0) + 36;
    this._detailLimit = Math.floor((windowInfo.windowHeight || 600) * 0.55);
    this.setData({ topInset });
    this.render();
  },

  onShow() {
    this._visible = true;
    this.render();
    this.refreshFutures(false);
    this.refreshOptions();
  },

  onHide() {
    this._visible = false;
    this.clearTimers();
    if (this.data.manualRefresh) this.setData({ manualRefresh: false });
  },

  onUnload() {
    this._visible = false;
    this.clearTimers();
  },

  clearTimers() {
    clearTimeout(this._futuresTimer);
    clearTimeout(this._optionsTimer);
    this._futuresTimer = null;
    this._optionsTimer = null;
  },

  emptyText(section) {
    if (section.status.level === 'error') return section.status.text;
    if (section.status.level === 'idle') return '正在读取' + section.title + '行情…';
    return '该页面暂无标的，可在设置中选择';
  },

  render() {
    const sections = this._board.sections();
    this._sections = sections;
    const active = sections.find(section => section.id === this._activeId) || sections[0];
    if (!active) return;
    this._activeSection = active;
    const view = buildView(active);
    this.setData({
      tabs: sections.map(section => ({
        id: section.id,
        title: section.title,
        active: section.id === active.id
      })),
      activeTitle: active.title,
      columns: view.columns,
      restColumns: view.restColumns,
      groups: view.groups,
      statusText: active.status.text,
      statusLevel: active.status.level,
      emptyText: this.emptyText(active)
    });
  },

  switchTab(event) {
    const id = event.currentTarget.dataset.id;
    if (!id || id === this._activeId) return;
    this._activeId = id;
    this.render();
  },

  refreshFutures(force) {
    if (!this._visible) return;
    clearTimeout(this._futuresTimer);
    this._futuresTimer = null;
    this._board.refreshFutures(force)
      .then(() => this.render())
      .catch(() => this.render())
      .then(() => {
        if (!this._visible) return;
        this._futuresTimer = setTimeout(
          () => this.refreshFutures(false),
          this._board.nextFuturesDelay()
        );
      });
  },

  refreshOptions() {
    if (!this._visible) return;
    clearTimeout(this._optionsTimer);
    this._optionsTimer = null;
    this._board.refreshOptions()
      .then(() => this.render())
      .catch(() => this.render())
      .then(() => {
        if (!this._visible) return;
        this._optionsTimer = setTimeout(() => this.refreshOptions(), this._board.optionsInterval);
      });
  },

  manualRefresh() {
    if (this.data.manualRefresh) return;
    this.setData({ manualRefresh: true });
    this.clearTimers();
    Promise.all([
      this._board.refreshFutures(true),
      this._board.refreshOptions()
    ])
      .catch(() => null)
      .then(() => {
        this.render();
        this.setData({ manualRefresh: false });
        if (!this._visible) return;
        this._futuresTimer = setTimeout(
          () => this.refreshFutures(false),
          this._board.nextFuturesDelay()
        );
        this._optionsTimer = setTimeout(() => this.refreshOptions(), this._board.optionsInterval);
      });
  },

  // MARK: - 设置弹层（完全由 section.facets 驱动）

  facetView(section) {
    return section.facets.map(facet => ({
      id: facet.id,
      title: facet.title,
      kind: facet.kind,
      options: facet.options.map(option => ({
        id: option.id,
        title: option.title,
        checked: (this._draft[facet.id] || []).indexOf(option.id) >= 0
      }))
    }));
  },

  openSettings() {
    const section = this._activeSection;
    if (!section || !section.facets.length) return;
    const draft = {};
    for (const facet of section.facets) {
      draft[facet.id] = facet.options.filter(option => option.selected).map(option => option.id);
    }
    this._draft = draft;
    this.setData({
      modal: 'settings',
      facets: this.facetView(section),
      facetWarning: false
    });
  },

  toggleFacet(event) {
    const { facet, value } = event.currentTarget.dataset;
    const values = (this._draft[facet] || []).slice();
    const index = values.indexOf(value);
    if (index >= 0) {
      if (values.length === 1) {
        this.setData({ facetWarning: true });
        return;
      }
      values.splice(index, 1);
    } else {
      values.push(value);
    }
    this._draft[facet] = values;
    this.setData({ facets: this.facetView(this._activeSection), facetWarning: false });
  },

  selectFacet(event) {
    const { facet, value } = event.currentTarget.dataset;
    this._draft[facet] = [value];
    this.setData({ facets: this.facetView(this._activeSection), facetWarning: false });
  },

  applySettings() {
    const section = this._activeSection;
    const multi = (section.facets || []).filter(facet => facet.kind === 'multi');
    for (const facet of multi) {
      if (!(this._draft[facet.id] || []).length) {
        this.setData({ facetWarning: true });
        return;
      }
    }
    this._board.applyFacets(section.id, this._draft);
    this.setData({ modal: '' });
    // 先用缓存按新设置即时重建，行情随后补上
    this.render();
    this.refreshFutures(true);
    this.refreshOptions();
  },

  resetFacets() {
    this._board.resetFacets(this._activeSection.id);
    this.setData({ modal: '' });
    this.render();
    this.refreshFutures(true);
    this.refreshOptions();
  },

  openDetails(event) {
    const { group: groupId, row: rowId } = event.currentTarget.dataset;
    const section = this._activeSection;
    if (!section || !rowId) return;
    const group = section.groups.find(item => item.id === groupId);
    if (!group) return;
    const row = group.rows.find(item => item.id === rowId);
    if (!row || !row.detail.length) return;
    this.setData({
      modal: 'details',
      detailTitle: group.name + ' · ' + (row.cells[0] ? row.cells[0].text : row.id),
      detailItems: row.detail,
      detailHeight: Math.min(this._detailLimit, row.detail.length * 37)
    });
  },

  closeModal() {
    this.setData({ modal: '' });
  },

  keepModalOpen() {}
});

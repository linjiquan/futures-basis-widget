const PRODUCTS = [
  { code: 'IH', name: '上证50' },
  { code: 'IF', name: '沪深300' },
  { code: 'IC', name: '中证500' },
  { code: 'IM', name: '中证1000' },
  { code: 'I', name: '铁矿石' },
  { code: 'M', name: '豆粕' }
];
const DEFAULT_SYMBOLS = ['IC', 'IM', 'I'];
const SELECTION_KEY = 'futures-basis/selected-symbols';
const SHANGHAI_OFFSET_MS = 8 * 60 * 60 * 1000;
const RETRY_MS = 15000;

function normalizeSelection(selection) {
  if (!Array.isArray(selection)) return DEFAULT_SYMBOLS.slice();
  const selected = PRODUCTS.filter(product => selection.includes(product.code)).map(product => product.code);
  return selected.length ? selected : DEFAULT_SYMBOLS.slice();
}

function loadSelection() {
  try {
    return normalizeSelection(wx.getStorageSync(SELECTION_KEY));
  } catch (error) {
    return DEFAULT_SYMBOLS.slice();
  }
}

function saveSelection(selected) {
  try {
    wx.setStorageSync(SELECTION_KEY, selected);
  } catch (error) {
    // The current session can still use the selection when local storage is full.
  }
}

function numeric(value) {
  return typeof value === 'number' && Number.isFinite(value);
}

function numberText(value, digits, signed = false, suffix = '') {
  if (!numeric(value)) return '—';
  const factor = Math.pow(10, digits);
  const units = Math.abs(value) * factor;
  const rounded = Math.round(units + units * Number.EPSILON) / factor;
  const sign = rounded === 0 ? '' : (value < 0 ? '-' : (signed ? '+' : ''));
  return sign + rounded.toFixed(digits) + suffix;
}

function shanghaiTimestamp(stamp) {
  return numeric(stamp) && stamp > 0
    ? new Date(stamp + SHANGHAI_OFFSET_MS).toISOString().slice(0, 19).replace('T', ' ')
    : '';
}

function changeStyle(changePct) {
  if (!numeric(changePct) || Math.abs(changePct) < 1e-9) return '';
  return changePct > 0 ? 'rise' : 'fall';
}

function priceDigits(product) {
  if (product === 'I') return 1;
  if (product === 'M') return 0;
  return 2;
}

function renderGroup(group) {
  const digits = priceDigits(group.code);
  const label = group.referenceCode || group.code;
  const timestamp = shanghaiTimestamp(group.stamp);
  return {
    code: group.code,
    name: group.name,
    label,
    priceText: numberText(group.price, digits),
    changeText: numberText(group.changePct, 2, true, '%'),
    changeClass: changeStyle(group.changePct),
    status: group.warning ? (group.status || '暂无报价') : (timestamp.slice(11) || group.status || ''),
    warning: !!group.warning,
    rows: (group.rows || []).map((row, index) => ({
      code: row.code,
      highlighted: row.highlightCode === undefined ? (digits === 2 && index === 0) : row.highlightCode,
      warning: !!row.stale || !numeric(row.price),
      priceText: numberText(row.price, digits === 2 ? 1 : digits),
      changeText: numberText(row.changePct, 2, true, '%'),
      changeClass: changeStyle(row.changePct),
      daysText: numeric(row.days) ? String(row.days) : '—',
      estimated: !!row.estimated,
      basisText: numberText(row.basis, digits, true),
      annualText: numberText(row.annual, 2, true, '%'),
      nearDelivery: !!row.nearDelivery
    }))
  };
}

function groupDetails(group, row) {
  const quote = row || group;
  const digits = priceDigits(group.code);
  const items = [];

  if (quote.status) items.push({ label: '状态', value: quote.status });
  items.push({ label: '价格', value: numberText(quote.price, row && digits === 2 ? 1 : digits) });
  items.push({ label: '涨跌额', value: numberText(quote.change, group.code === 'M' ? 0 : 2, true) });
  items.push({ label: '涨跌幅', value: numberText(quote.changePct, 2, true, '%') });
  if (quote.tradeDate) items.push({ label: '交易日', value: quote.tradeDate });
  if (quote.source) items.push({ label: '报价来源', value: quote.source });
  if (quote.stamp) items.push({ label: '报价时间', value: shanghaiTimestamp(quote.stamp) });

  if (row) {
    const commodity = group.code === 'I' || group.code === 'M';
    items.push({ label: '基差', value: numberText(row.basis, digits, true) });
    items.push({ label: '年化贴水', value: numberText(row.annual, 2, true, '%') });
    if (numeric(row.basis) && numeric(row.referencePrice) && row.referencePrice > 0) {
      items.push({ label: '贴水率', value: numberText(row.basis / row.referencePrice * 100, 2, true, '%') });
    }
    if (row.expiry) {
      items.push({
        label: commodity ? '个人持仓截止日' : '交割日',
        value: row.expiry + (row.estimated ? '（预估）' : '')
      });
    }
    if (numeric(row.referencePrice)) {
      items.push({
        label: commodity ? '配对近月' : '配对现货',
        value: [row.referenceCode, numberText(row.referencePrice, digits), row.referenceSource,
          shanghaiTimestamp(row.referenceStamp)].filter(Boolean).join(' · ')
      });
    }
    if (row.referenceExpiry) items.push({ label: '近月持仓截止日', value: row.referenceExpiry });
  }

  return items;
}

function choices(selected) {
  return PRODUCTS.map(product => ({
    code: product.code,
    name: product.name,
    checked: selected.includes(product.code)
  }));
}

Page({
  data: {
    groups: [],
    meta: '连接中',
    signal: 'idle',
    emptyText: '正在读取实时贴水行情…',
    manualRefresh: false,
    topInset: 0,
    modal: '',
    symbolChoices: [],
    detailTitle: '',
    detailItems: [],
    detailHeight: 0
  },

  onLoad() {
    this._engine = getApp().getEngine();
    this._selected = loadSelection();
    this._revision = 0;
    // Keep the original full-width toolbar clear of the Mini Program capsule.
    const capsule = typeof wx.getMenuButtonBoundingClientRect === 'function' ? wx.getMenuButtonBoundingClientRect() : null;
    const windowInfo = typeof wx.getWindowInfo === 'function' ? wx.getWindowInfo() : wx.getSystemInfoSync();
    const topInset = capsule && capsule.bottom > 0 ? capsule.bottom + 4 : (windowInfo.statusBarHeight || 0) + 36;
    this._detailLimit = Math.floor((windowInfo.windowHeight || 600) * 0.55);
    this.setData({ topInset });
  },

  onShow() {
    this._visible = true;
    this.renderSnapshot(this._engine.snapshot(this._selected, Date.now()));
    this.refresh(false);
  },

  onHide() {
    this._visible = false;
    this._queued = false;
    this.clearRefreshTimer();
    if (this.data.manualRefresh) this.setData({ manualRefresh: false });
  },

  onUnload() {
    this._visible = false;
    this._queued = false;
    this.clearRefreshTimer();
  },

  clearRefreshTimer() {
    clearTimeout(this._timer);
    this._timer = null;
  },

  renderSnapshot(snapshot) {
    if (!snapshot) return;
    this._model = snapshot;
    const date = snapshot.tradeDate || shanghaiTimestamp(snapshot.asOf).slice(0, 10);
    const meta = [date && date.slice(5), snapshot.mode].filter(Boolean).join(' · ');
    const live = typeof snapshot.isLive === 'boolean' ? snapshot.isLive : /^(盘中|日盘|夜盘)$/.test(snapshot.mode);
    this.setData({
      groups: (snapshot.groups || []).map(renderGroup),
      meta: meta || '连接中',
      signal: snapshot.hasError ? 'warn' : (live ? 'live' : 'idle'),
      emptyText: snapshot.hasError ? '暂无有效报价' : '正在读取实时贴水行情…'
    });
  },

  refresh(force) {
    if (!this._visible) return;
    this.clearRefreshTimer();
    if (force && !this.data.manualRefresh) this.setData({ manualRefresh: true });
    if (this._request) {
      if (this._request.revision !== this._revision || (force && !this._request.force)) this._queued = true;
      return;
    }

    const request = { revision: this._revision, force };
    const selected = this._selected.slice();
    this._request = request;
    let wait = RETRY_MS;
    Promise.resolve()
      .then(() => this._engine.refresh(selected, Date.now(), force))
      .then(snapshot => {
        if (this._visible && request.revision === this._revision) this.renderSnapshot(snapshot);
        if (snapshot && numeric(snapshot.nextRefreshMs)) wait = snapshot.nextRefreshMs;
      })
      .catch(() => {
        if (this._visible && request.revision === this._revision) {
          this.renderSnapshot(this._engine.snapshot(selected, Date.now()));
          this.setData({ signal: 'warn', emptyText: '行情暂未取得，点击刷新重试' });
        }
      })
      .finally(() => {
        this._request = null;
        if (!this._visible) return;
        if (this._queued) {
          this._queued = false;
          this.refresh(true);
          return;
        }
        if (this.data.manualRefresh) this.setData({ manualRefresh: false });
        this._timer = setTimeout(() => this.refresh(false), Math.max(500, wait));
      });
  },

  manualRefresh() {
    this.refresh(true);
  },

  openSymbols() {
    this._draft = this._selected.slice();
    this.setData({ modal: 'symbols', symbolChoices: choices(this._draft) });
  },

  toggleSymbol(event) {
    const code = event.currentTarget.dataset.code;
    const index = this._draft.indexOf(code);
    if (index >= 0) {
      if (this._draft.length === 1) {
        wx.showToast({ title: '至少保留 1 个显示标的', icon: 'none' });
        return;
      }
      this._draft.splice(index, 1);
    } else {
      this._draft.push(code);
    }
    this.setData({ symbolChoices: choices(this._draft) });
  },

  confirmSymbols() {
    this.applySymbols(this._draft);
  },

  restoreSymbols() {
    this.applySymbols(DEFAULT_SYMBOLS);
  },

  applySymbols(selection) {
    this.closeModal();
    const next = normalizeSelection(selection);
    if (next.join(',') === this._selected.join(',')) return;
    this._selected = next;
    this._revision++;
    saveSelection(next);
    this.renderSnapshot(this._engine.snapshot(next, Date.now()));
    this.refresh(true);
  },

  openDetails(event) {
    const { product, contract } = event.currentTarget.dataset;
    const groups = this._model ? this._model.groups || [] : [];
    const group = groups.find(item => item.code === product);
    if (!group) return;
    const row = contract && (group.rows || []).find(item => item.code === contract);
    const detailItems = groupDetails(group, row);
    this.setData({
      modal: 'details',
      detailTitle: row ? group.name + ' · ' + row.code : group.name + ' ' + (group.referenceCode || group.code),
      detailItems,
      detailHeight: Math.min(this._detailLimit, detailItems.length * 37 + (row && row.referencePrice ? 18 : 0))
    });
  },

  closeModal() {
    this.setData({ modal: '' });
  },

  keepModalOpen() {}
});

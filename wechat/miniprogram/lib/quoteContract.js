// 跨端行情契约（与 macos/Sources/QuoteContract.swift 同构）。
// 数据层只产出 QuoteBoard，页面层只按 columns/cells 渲染，不做任何行情计算。

const SHANGHAI_OFFSET_MS = 8 * 3600 * 1000;

const FUTURES_CATALOG = [
  { id: 'IH', name: '上证50' },
  { id: 'IF', name: '沪深300' },
  { id: 'IC', name: '中证500' },
  { id: 'IM', name: '中证1000' },
  { id: 'I', name: '铁矿石' },
  { id: 'M', name: '豆粕' }
];

const OPTIONS_CATALOG = [
  { id: '510050', name: '50ETF' },
  { id: '510300', name: '300ETF' },
  { id: '510500', name: '500ETF' },
  { id: '159915', name: '创业板ETF' },
  { id: '588000', name: '科创50ETF' }
];

// 中金所股指期权，id 即合约代码前缀
const INDEX_OPTIONS_CATALOG = [
  { id: 'IO', name: '沪深300' },
  { id: 'MO', name: '中证1000' },
  { id: 'HO', name: '上证50' }
];

const DEFAULT_FUTURES = ['IC', 'IM', 'I'];
const DEFAULT_OPTIONS = ['510300', '510500'];
const DEFAULT_INDEX_OPTIONS = ['IO', 'MO', 'HO'];
// 旧版本默认期权标的，升级时迁移到新默认
const LEGACY_DEFAULT_OPTIONS = ['510050', '510300'];

const SECTION = { futures: 'futures', options: 'options', indexOptions: 'indexOptions' };
const FACET = { underlyings: 'underlyings', side: 'side', month: 'month' };
const SIDES = [
  { id: 'all', name: '认购+认沽' },
  { id: 'call', name: '认购' },
  { id: 'put', name: '认沽' }
];

const SETTINGS_KEY = 'quote.settings.v1';

function number(value, digits, signed = false, suffix = '') {
  if (typeof value !== 'number' || !Number.isFinite(value)) return '—';
  const factor = Math.pow(10, digits);
  const magnitude = Math.round(Math.abs(value) * factor) / factor;
  const sign = magnitude === 0 ? '' : (value < 0 ? '-' : (signed ? '+' : ''));
  return sign + magnitude.toFixed(digits) + suffix;
}

function stamp(ms) {
  if (typeof ms !== 'number' || !Number.isFinite(ms) || ms <= 0) return '';
  return new Date(ms + SHANGHAI_OFFSET_MS).toISOString().slice(0, 19).replace('T', ' ');
}

function clock(ms) {
  const text = stamp(ms);
  return text ? text.slice(11) : '';
}

function day(ms) {
  const text = stamp(ms);
  return text ? text.slice(0, 10) : '';
}

function tone(value) {
  if (typeof value !== 'number' || !Number.isFinite(value) || Math.abs(value) < 1e-9) return 'normal';
  return value > 0 ? 'up' : 'down';
}

function ordered(ids, catalog) {
  const wanted = Array.isArray(ids) ? ids : [];
  return catalog.map(item => item.id).filter(id => wanted.indexOf(id) >= 0);
}

function nameOf(id, catalog) {
  const item = catalog.find(entry => entry.id === id);
  return item ? item.name : id;
}

function defaultSettings() {
  return {
    futures: DEFAULT_FUTURES.slice(),
    options: DEFAULT_OPTIONS.slice(),
    indexOptions: DEFAULT_INDEX_OPTIONS.slice(),
    optionSide: 'call',
    optionMonth: null
  };
}

function normalizeSettings(saved) {
  const settings = defaultSettings();
  if (!saved || typeof saved !== 'object') return settings;
  const futures = ordered(saved.futures, FUTURES_CATALOG);
  if (futures.length) settings.futures = futures;
  let options = ordered(saved.options, OPTIONS_CATALOG);
  // 旧默认（50ETF+300ETF）在用户未自定义过时迁移到新默认（300ETF+500ETF）
  if (options.join(',') === LEGACY_DEFAULT_OPTIONS.join(',')) options = DEFAULT_OPTIONS.slice();
  if (options.length) settings.options = options;
  // 旧存档没有股指期权字段，缺省时落到默认目录
  const indexOptions = ordered(saved.indexOptions, INDEX_OPTIONS_CATALOG);
  if (indexOptions.length) settings.indexOptions = indexOptions;
  if (SIDES.some(side => side.id === saved.optionSide)) settings.optionSide = saved.optionSide;
  if (typeof saved.optionMonth === 'string' && saved.optionMonth) settings.optionMonth = saved.optionMonth;
  return settings;
}

function loadSettings(storage) {
  try {
    const saved = storage.get(SETTINGS_KEY);
    return normalizeSettings(typeof saved === 'string' ? JSON.parse(saved) : saved);
  } catch (error) {
    return defaultSettings();
  }
}

function saveSettings(storage, settings) {
  try {
    storage.set(SETTINGS_KEY, {
      futures: settings.futures,
      options: settings.options,
      indexOptions: settings.indexOptions,
      optionSide: settings.optionSide,
      optionMonth: settings.optionMonth
    });
  } catch (error) {
    // 存储写满时仍以内存中的设置为准
  }
}

module.exports = {
  SHANGHAI_OFFSET_MS,
  FUTURES_CATALOG,
  OPTIONS_CATALOG,
  INDEX_OPTIONS_CATALOG,
  DEFAULT_FUTURES,
  DEFAULT_OPTIONS,
  DEFAULT_INDEX_OPTIONS,
  SECTION,
  FACET,
  SIDES,
  number,
  stamp,
  clock,
  day,
  tone,
  ordered,
  nameOf,
  defaultSettings,
  normalizeSettings,
  loadSettings,
  saveSettings
};

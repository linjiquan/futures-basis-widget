// 行情看板数据层：把期货引擎快照、ETF 期权链与股指期权链规范化成同一份 QuoteBoard，
// 页面只负责按 columns/cells 渲染（对应 macos/Sources/QuoteStore.swift 的三个适配器）。

const contract = require('./quoteContract');
const optionMath = require('./optionMath');

const FUTURES_COLUMNS = [
  { id: 'code', title: '代码', width: 112, align: 'leading' },
  { id: 'price', title: '价格', width: 75, align: 'trailing' },
  { id: 'changePct', title: '涨跌幅', width: 73, align: 'trailing' },
  { id: 'days', title: '天数', width: 51, align: 'trailing' },
  { id: 'basis', title: '基差', width: 73, align: 'trailing' },
  { id: 'annual', title: '年化', width: 84, align: 'trailing' }
];

const OPTION_COLUMNS = [
  { id: 'code', title: '代码', width: 96, align: 'leading' },
  { id: 'premium', title: '权利金', width: 62, align: 'trailing' },
  { id: 'changePct', title: '涨跌', width: 54, align: 'trailing' },
  { id: 'days', title: '天数', width: 34, align: 'trailing' },
  { id: 'basis', title: '基差', width: 60, align: 'trailing' },
  { id: 'basisRate', title: '基差率', width: 56, align: 'trailing' },
  { id: 'annual', title: '年化', width: 58, align: 'trailing' },
  { id: 'delta', title: 'Delta', width: 48, align: 'trailing' },
  { id: 'iv', title: '波动率', width: 56, align: 'trailing' }
];

const OPTIONS_INTERVAL = 20000;

// ETF 期权以元计价（权利金 4 位、基差 3 位、行权价精确到 0.001）
const ETF_DIGITS = { premium: 4, price: 3, strikeScale: 1000 };

// 股指期权以指数点计价（1 位小数、行权价是整数点），缺失时沿用 ETF 精度
function digitsOf(item) {
  return {
    premium: typeof item.premiumDigits === 'number' ? item.premiumDigits : ETF_DIGITS.premium,
    price: typeof item.priceDigits === 'number' ? item.priceDigits : ETF_DIGITS.price,
    strikeScale: typeof item.strikeScale === 'number' ? item.strikeScale : ETF_DIGITS.strikeScale
  };
}

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

function cell(text, options = {}) {
  return {
    text,
    tone: options.tone || 'normal',
    strong: !!options.strong,
    small: !!options.small,
    badge: !!options.badge,
    dot: !!options.dot,
    span: options.span || 1,
    note: options.note || null,
    noteTone: options.noteTone || null
  };
}

function field(label, value) {
  return { label, value };
}

// 铁矿石 1 位小数、豆粕 0 位；股指无商品精度
function commodityDigits(code) {
  if (code === 'I') return 1;
  if (code === 'M') return 0;
  return null;
}

function quoteFields(quote, digits) {
  const fields = [field('价格', contract.number(quote.price, digits))];
  if (quote.status) fields.unshift(field('状态', quote.status));
  fields.push(field('涨跌额', contract.number(quote.change, digits === 0 ? 0 : 2, true)));
  fields.push(field('涨跌幅', contract.number(quote.changePct, 2, true, '%')));
  if (quote.tradeDate) fields.push(field('交易日', quote.tradeDate));
  if (quote.source) fields.push(field('报价来源', quote.source));
  const time = contract.stamp(quote.stamp);
  if (time) fields.push(field('报价时间', time));
  return fields;
}

function createBoard({ engine, chain, indexChain, storage }) {
  let settings = contract.loadSettings(storage);
  const chains = {};
  const indexChains = {};
  let snapshot = null;
  let optionsUpdatedAt = null;
  let optionsFailures = [];
  let indexOptionsUpdatedAt = null;
  let indexOptionsFailures = [];
  let futuresFailed = false;
  let built = { futures: null, options: null, indexOptions: null };

  // MARK: - 期货贴水

  function futuresFacets() {
    return [{
      id: contract.FACET.underlyings,
      title: '显示标的',
      kind: 'multi',
      options: contract.FUTURES_CATALOG.map(item => ({
        id: item.id,
        title: item.name + ' (' + item.id + ')',
        selected: settings.futures.indexOf(item.id) >= 0
      }))
    }];
  }

  function futuresRow(row, group, digits) {
    const dayText = typeof row.days === 'number' && Number.isFinite(row.days) ? String(row.days) : '—';
    const cells = [
      cell(row.code, {
        strong: true,
        badge: row.highlightCode === true,
        dot: !!row.stale || !(typeof row.price === 'number' && Number.isFinite(row.price))
      }),
      cell(contract.number(row.price, digits === null ? 1 : digits)),
      cell(contract.number(row.changePct, 2, true, '%'), { tone: contract.tone(row.changePct) }),
      cell(dayText, { tone: 'muted', small: !!row.estimated }),
      cell(contract.number(row.basis, digits === null ? 2 : digits, true), { strong: true }),
      cell(contract.number(row.annual, 2, true, '%'), {
        strong: true,
        note: row.nearDelivery ? '临近交割' : null,
        noteTone: 'warn'
      })
    ];

    const detail = quoteFields({
      status: row.status,
      price: row.price,
      change: row.change,
      changePct: row.changePct,
      source: row.source,
      stamp: row.stamp,
      tradeDate: row.tradeDate
    }, digits === null ? 2 : digits);
    detail.push(field('基差', contract.number(row.basis, digits === null ? 2 : digits, true)));
    detail.push(field('年化贴水', contract.number(row.annual, 2, true, '%')));
    if (typeof row.basis === 'number' && typeof row.referencePrice === 'number' && row.referencePrice > 0) {
      detail.push(field('贴水率', contract.number(row.basis / row.referencePrice * 100, 2, true, '%')));
    }
    if (row.expiry) {
      const label = digits === null ? '交割日' : '个人持仓截止日';
      detail.push(field(label, row.expiry + (row.estimated ? '（预估）' : '')));
    }
    if (typeof row.referencePrice === 'number' && Number.isFinite(row.referencePrice)) {
      const values = [
        row.referenceCode || '',
        contract.number(row.referencePrice, digits === null ? 2 : digits),
        row.referenceSource || '',
        contract.stamp(row.referenceStamp)
      ].filter(Boolean);
      detail.push(field(digits === null ? '配对现货' : '配对近月', values.join(' · ')));
    }
    if (row.referenceExpiry) detail.push(field('近月持仓截止日', row.referenceExpiry));

    return { id: row.code, cells, detail };
  }

  function buildFutures() {
    if (built.futures) return built.futures;
    const groups = (snapshot ? snapshot.groups || [] : []).map(group => {
      const digits = commodityDigits(group.code);
      const priceDigits = digits === null ? 2 : digits;
      const label = group.referenceCode || group.code;
      const timestamp = contract.stamp(group.stamp);
      const statusText = group.warning || !timestamp
        ? (group.status || '暂无报价')
        : timestamp.slice(11);
      return {
        id: group.code,
        name: group.name,
        subtitle: label,
        cells: [
          cell(contract.number(group.price, priceDigits), { strong: true }),
          cell(contract.number(group.changePct, 2, true, '%'), { tone: contract.tone(group.changePct) }),
          cell(statusText, {
            tone: group.warning ? 'warn' : 'muted',
            small: true,
            span: Math.max(1, FUTURES_COLUMNS.length - 2)
          })
        ],
        rows: (group.rows || []).map(row => futuresRow(row, group, digits))
      };
    });

    let status = { text: '连接中', level: 'idle' };
    if (snapshot) {
      const date = (snapshot.tradeDate || '').split('-').slice(-2).join('-');
      const text = [date, snapshot.mode].filter(Boolean).join(' · ');
      status = {
        text: text || '连接中',
        level: snapshot.hasError ? 'error' : (snapshot.isLive ? 'live' : 'stale')
      };
    }
    if (futuresFailed && !groups.length) status = { text: '行情暂未取得', level: 'error' };

    built.futures = {
      id: contract.SECTION.futures,
      title: '期货贴水',
      columns: FUTURES_COLUMNS,
      groups,
      facets: futuresFacets(),
      status
    };
    return built.futures;
  }

  // MARK: - ETF 期权

  function matchesSide(item, side) {
    if (side === 'all') return true;
    return item.side === side;
  }

  function availableMonths() {
    const found = {};
    for (const id of contract.ordered(settings.options, contract.OPTIONS_CATALOG)) {
      const payload = chains[id];
      if (!payload) continue;
      for (const item of payload.contracts) {
        if (!matchesSide(item, settings.optionSide)) continue;
        if (found[item.monthLabel] === undefined) found[item.monthLabel] = item.expiry;
      }
    }
    return Object.keys(found).sort((a, b) => found[a] - found[b]);
  }

  function optionsFacets(months, month) {
    return [
      {
        id: contract.FACET.underlyings,
        title: '显示标的',
        kind: 'multi',
        options: contract.OPTIONS_CATALOG.map(item => ({
          id: item.id,
          title: item.name + ' (' + item.id + ')',
          selected: settings.options.indexOf(item.id) >= 0
        }))
      },
      {
        id: contract.FACET.side,
        title: '方向',
        kind: 'single',
        options: contract.SIDES.map(item => ({
          id: item.id,
          title: item.name,
          selected: settings.optionSide === item.id
        }))
      },
      {
        id: contract.FACET.month,
        title: '月份',
        kind: 'single',
        options: [{ id: '', title: '全部月份', selected: month === null }].concat(
          months.map(label => ({ id: label, title: label, selected: month === label }))
        )
      }
    ];
  }

  // 同一到期月里除权调整合约（名称带 A）与标准行权价并存，按 0.01 归并且优先标准合约；
  // 合并键必须带方向，否则「认购+认沽」里同档认购与认沽会互相吞并。
  function dedupe(items) {
    const result = {};
    for (const item of items) {
      const key = item.monthLabel + '-' + (item.side === 'call' ? 'C' : 'P') + '-' + Math.round(item.strike * 100);
      const existing = result[key];
      if (!existing) {
        result[key] = item;
      } else if (/A$/.test(existing.name) && !/A$/.test(item.name)) {
        result[key] = item;
      }
    }
    return Object.keys(result).map(key => result[key]);
  }

  function shortCode(item, digits) {
    const month = item.monthLabel.replace('月', '');
    const strike = Math.round(item.strike * digits.strikeScale);
    // 除权调整合约乘数与标准合约不同，短代码必须保留 A 标记
    const adjusted = /A$/.test(item.name) ? 'A' : '';
    return (item.side === 'call' ? 'C' : 'P') + month + '-' + strike + adjusted;
  }

  function optionRow(item, payload, strikes, atmIndex, atmStrike, contracts, digits = ETF_DIGITS) {
    const now = Date.now();
    const days = optionMath.daysLeft(item.expiry, now);
    const call = item.side === 'call';
    const spot = payload.spot;
    const intrinsicValue = optionMath.intrinsic(spot, item.strike, call);
    const timeValue = item.premium - intrinsicValue;
    const vol = optionMath.impliedVol(item.premium, spot, item.strike, days, call);
    const deltaValue = vol === null ? null
      : optionMath.delta(spot, item.strike, days, vol, call);
    const annualized = days > 0 && timeValue > 0
      ? timeValue / item.strike * 365 / days * 100
      : null;

    const index = strikes.indexOf(item.strike);
    const position = index >= 0 ? index : atmIndex;
    const distance = Math.abs(position - atmIndex);
    let tag = '平';
    if (distance > 0) {
      tag = call
        ? (position < atmIndex ? '实' + distance : '虚' + distance)
        : (position > atmIndex ? '实' + distance : '虚' + distance);
    }

    const pairedItem = item.pairedCode
      ? contracts.find(other => other.code === item.pairedCode)
      : null;
    // 基差 = 行权价 - 标的现价；基差率 = 基差 / 现价
    const basis = item.strike - spot;
    const basisRate = spot > 0 ? basis / spot * 100 : null;

    const detail = [
      field('档位', tag),
      field('合约', item.name + ' · ' + item.code),
      field('到期日', contract.day(item.expiry)),
      field('剩余天数', days + ' 天'),
      field('标的价格', contract.number(spot, digits.price)),
      field('基差', contract.number(basis, digits.price, true)),
      field('基差率', contract.number(basisRate, 1, true, '%')),
      field('内在价值', contract.number(intrinsicValue, digits.premium)),
      field('时间价值', contract.number(timeValue, digits.premium))
    ];
    if (vol !== null) detail.push(field('隐含波动率', contract.number(vol * 100, 1, false, '%')));
    if (deltaValue !== null) detail.push(field('Delta', contract.number(deltaValue, 2)));
    if (pairedItem) {
      detail.push(field(call ? '同档认沽' : '同档认购', contract.number(pairedItem.premium, digits.premium)));
    }
    detail.push(field('成交量', Math.round(item.volume) + ' 张'));
    detail.push(field('持仓量', Math.round(item.openInterest) + ' 张'));
    if (annualized !== null) detail.push(field('年化', contract.number(annualized, 1, false, '%')));

    return {
      id: item.code,
      cells: [
        cell(shortCode(item, digits), { tone: item.strike === atmStrike ? 'accent' : 'normal', strong: true }),
        cell(contract.number(item.premium, digits.premium), { strong: true }),
        cell(contract.number(item.changePct, 1, true, '%'), { tone: contract.tone(item.changePct) }),
        cell(String(days), { tone: 'muted' }),
        cell(contract.number(basis, digits.price, true), { strong: true }),
        cell(contract.number(basisRate, 1, true, '%')),
        cell(contract.number(annualized, 1, true, '%'), {
          tone: annualized === null ? 'muted' : 'normal',
          strong: true
        }),
        cell(contract.number(deltaValue, 2), { tone: 'muted' }),
        cell(contract.number(vol === null ? null : vol * 100, 1, false, '%'), {
          tone: vol === null ? 'muted' : 'normal'
        })
      ],
      detail
    };
  }

  function buildOptions() {
    if (built.options) return built.options;

    const ids = contract.ordered(settings.options, contract.OPTIONS_CATALOG);
    const months = availableMonths();
    const month = settings.optionMonth && months.indexOf(settings.optionMonth) >= 0
      ? settings.optionMonth
      : null;

    const groups = [];
    for (const id of ids) {
      const payload = chains[id];
      if (!payload) continue;

      const contracts = payload.contracts;
      const sideContracts = dedupe(contracts.filter(item => matchesSide(item, settings.optionSide)));
      // 所选月份在这个标的上不存在时（各标的挂牌月份不一致）退回该标的全部月份，
      // 否则整组会被筛空而消失，看起来像「只有某一只标的有数据」
      const monthScope = month ? sideContracts.filter(item => item.monthLabel === month) : sideContracts;
      const scope = monthScope.length ? monthScope : sideContracts;
      if (!scope.length) continue;

      const strikes = Array.from(new Set(scope.map(item => item.strike))).sort((a, b) => a - b);
      let atmIndex = 0;
      for (let i = 1; i < strikes.length; i++) {
        if (Math.abs(strikes[i] - payload.spot) < Math.abs(strikes[atmIndex] - payload.spot)) atmIndex = i;
      }
      const atmStrike = strikes[atmIndex];

      // 展示所选范围内全部档位：先按到期月，再按行权价，同档认购在前
      const rows = scope
        .slice()
        .sort((a, b) => {
          if (a.expiry !== b.expiry) return a.expiry - b.expiry;
          if (a.strike !== b.strike) return a.strike - b.strike;
          if (a.side !== b.side) return a.side === 'call' ? -1 : 1;
          return a.code < b.code ? -1 : (a.code > b.code ? 1 : 0);
        })
        .map(item => optionRow(item, payload, strikes, atmIndex, atmStrike, contracts));

      groups.push({
        id,
        name: contract.nameOf(id, contract.OPTIONS_CATALOG),
        // 标的名已能唯一识别，代码列要放 8 列数据，不再叠一行标的代码
        subtitle: '',
        cells: [
          cell(contract.number(payload.spot, 3), { strong: true }),
          cell(contract.number(payload.spotChangePct, 2, true, '%'), {
            tone: contract.tone(payload.spotChangePct)
          }),
          cell(contract.clock(optionsUpdatedAt), {
            tone: 'muted',
            small: true,
            span: Math.max(1, OPTION_COLUMNS.length - 2)
          })
        ],
        rows
      });
    }

    let status = { text: '连接中', level: 'idle' };
    if (optionsUpdatedAt) {
      status = { text: '期权 · ' + contract.clock(optionsUpdatedAt), level: 'live' };
    }
    if (optionsFailures.length) {
      status = { text: '未取得: ' + optionsFailures.join('、'), level: 'stale' };
    }
    if (!Object.keys(chains).length && optionsFailures.length) {
      status = { text: '期权行情暂未取得', level: 'error' };
    }

    built.options = {
      id: contract.SECTION.options,
      title: 'ETF期权',
      columns: OPTION_COLUMNS,
      groups,
      facets: optionsFacets(months, month),
      status
    };
    return built.options;
  }

  // MARK: - 股指期权

  function indexAvailableMonths() {
    const found = {};
    for (const id of contract.ordered(settings.indexOptions, contract.INDEX_OPTIONS_CATALOG)) {
      const payload = indexChains[id];
      if (!payload) continue;
      for (const item of payload.contracts) {
        if (!matchesSide(item, settings.optionSide)) continue;
        if (found[item.monthLabel] === undefined) found[item.monthLabel] = item.expiry;
      }
    }
    return Object.keys(found).sort((a, b) => found[a] - found[b]);
  }

  function indexOptionsFacets(months, month) {
    return [
      {
        id: contract.FACET.underlyings,
        title: '显示标的',
        kind: 'multi',
        options: contract.INDEX_OPTIONS_CATALOG.map(item => ({
          id: item.id,
          title: item.name + ' (' + item.id + ')',
          selected: settings.indexOptions.indexOf(item.id) >= 0
        }))
      },
      {
        id: contract.FACET.side,
        title: '方向',
        kind: 'single',
        options: contract.SIDES.map(item => ({
          id: item.id,
          title: item.name,
          selected: settings.optionSide === item.id
        }))
      },
      {
        id: contract.FACET.month,
        title: '月份',
        kind: 'single',
        options: [{ id: '', title: '全部月份', selected: month === null }].concat(
          months.map(label => ({ id: label, title: label, selected: month === label }))
        )
      }
    ];
  }

  function buildIndexOptions() {
    if (built.indexOptions) return built.indexOptions;

    const ids = contract.ordered(settings.indexOptions, contract.INDEX_OPTIONS_CATALOG);
    const months = indexAvailableMonths();
    const month = settings.optionMonth && months.indexOf(settings.optionMonth) >= 0
      ? settings.optionMonth
      : null;

    const groups = [];
    for (const id of ids) {
      const payload = indexChains[id];
      if (!payload) continue;

      const sideContracts = payload.contracts.filter(item => matchesSide(item, settings.optionSide));
      // 所选月份在该品种上没有合约时退回全部月份，避免整组消失
      const filtered = month ? sideContracts.filter(item => item.monthLabel === month) : sideContracts;
      const scope = filtered.length ? filtered : sideContracts;
      if (!scope.length) continue;

      const strikes = Array.from(new Set(scope.map(item => item.strike))).sort((a, b) => a - b);
      let atmIndex = 0;
      for (let i = 1; i < strikes.length; i++) {
        if (Math.abs(strikes[i] - payload.spot) < Math.abs(strikes[atmIndex] - payload.spot)) atmIndex = i;
      }
      const atmStrike = strikes[atmIndex];

      // 展示所选范围内全部档位：先按到期月，再按行权价，同档认购在前
      const rows = scope
        .slice()
        .sort((a, b) => {
          if (a.expiry !== b.expiry) return a.expiry - b.expiry;
          if (a.strike !== b.strike) return a.strike - b.strike;
          if (a.side !== b.side) return a.side === 'call' ? -1 : 1;
          return a.code < b.code ? -1 : (a.code > b.code ? 1 : 0);
        })
        .map(item => optionRow(item, payload, strikes, atmIndex, atmStrike, payload.contracts, digitsOf(item)));

      groups.push({
        id,
        name: contract.nameOf(id, contract.INDEX_OPTIONS_CATALOG),
        // 标的指数之外再标品种代码，IO/MO/HO 的合约月份口径不同
        subtitle: id,
        cells: [
          cell(contract.number(payload.spot, 2), { strong: true }),
          cell(contract.number(payload.spotChangePct, 2, true, '%'), {
            tone: contract.tone(payload.spotChangePct)
          }),
          cell(contract.clock(indexOptionsUpdatedAt), {
            tone: 'muted',
            small: true,
            span: Math.max(1, OPTION_COLUMNS.length - 2)
          })
        ],
        rows
      });
    }

    let status = { text: '连接中', level: 'idle' };
    if (indexOptionsUpdatedAt) {
      status = { text: '股指期权 · ' + contract.clock(indexOptionsUpdatedAt), level: 'live' };
    }
    if (indexOptionsFailures.length) {
      status = { text: '未取得: ' + indexOptionsFailures.join('、'), level: 'stale' };
    }
    if (!Object.keys(indexChains).length && indexOptionsFailures.length) {
      status = { text: '股指期权行情暂未取得', level: 'error' };
    }

    built.indexOptions = {
      id: contract.SECTION.indexOptions,
      title: '股指期权',
      columns: OPTION_COLUMNS,
      groups,
      facets: indexOptionsFacets(months, month),
      status
    };
    return built.indexOptions;
  }

  // MARK: - 刷新

  async function refreshFuturesInner(force) {
    try {
      const next = await engine.refresh(settings.futures, Date.now(), force);
      if (next) {
        snapshot = next;
        futuresFailed = false;
      }
    } catch (error) {
      futuresFailed = true;
    }
    built.futures = null;
  }

  async function refreshOptionsInner() {
    const ids = contract.ordered(settings.options, contract.OPTIONS_CATALOG);
    const failures = [];
    let updated = false;
    for (let i = 0; i < ids.length; i++) {
      // 标的之间留出间隔，避免短时间内打满东财的频率限制
      if (i > 0) await sleep(250);
      const name = contract.nameOf(ids[i], contract.OPTIONS_CATALOG);
      try {
        const payload = await chain.fetch(ids[i]);
        chains[ids[i]] = payload;
        updated = true;
        // 认沽链失败时认沽/认购+认沽视图会缺一半数据，必须在状态里可见
        if (payload.missingPuts && settings.optionSide !== 'call') failures.push(name + '·认沽');
      } catch (error) {
        failures.push(name);
      }
    }
    optionsFailures = failures;
    if (updated) optionsUpdatedAt = Date.now();
    built.options = null;
  }

  async function refreshIndexOptionsInner() {
    const ids = contract.ordered(settings.indexOptions, contract.INDEX_OPTIONS_CATALOG);
    const failures = [];
    let updated = false;
    for (let i = 0; i < ids.length; i++) {
      // 标的之间留出间隔，避免短时间内打满中金所的频率限制
      if (i > 0) await sleep(200 + Math.round(Math.random() * 50));
      const name = contract.nameOf(ids[i], contract.INDEX_OPTIONS_CATALOG);
      try {
        const payload = await indexChain.fetch(ids[i]);
        indexChains[ids[i]] = payload;
        updated = true;
      } catch (error) {
        failures.push(name);
      }
    }
    indexOptionsFailures = failures;
    if (updated) indexOptionsUpdatedAt = Date.now();
    built.indexOptions = null;
  }

  // 期货与期权各自串行，互不阻塞：盘中期货 4.5s 一轮，期权固定 20s
  let futuresInFlight = null;
  let optionsInFlight = null;
  let indexOptionsInFlight = null;

  function refreshFutures(force) {
    if (futuresInFlight) return futuresInFlight;
    futuresInFlight = refreshFuturesInner(force).then(() => {
      futuresInFlight = null;
      return buildFutures();
    }, error => {
      futuresInFlight = null;
      throw error;
    });
    return futuresInFlight;
  }

  function refreshOptions() {
    if (optionsInFlight) return optionsInFlight;
    optionsInFlight = refreshOptionsInner().then(() => {
      optionsInFlight = null;
      return buildOptions();
    }, error => {
      optionsInFlight = null;
      throw error;
    });
    return optionsInFlight;
  }

  function refreshIndexOptions() {
    if (indexOptionsInFlight) return indexOptionsInFlight;
    indexOptionsInFlight = refreshIndexOptionsInner().then(() => {
      indexOptionsInFlight = null;
      return buildIndexOptions();
    }, error => {
      indexOptionsInFlight = null;
      throw error;
    });
    return indexOptionsInFlight;
  }

  function refresh(force = false) {
    return Promise.all([
      refreshFutures(force), refreshOptions(), refreshIndexOptions()
    ]).then(sections);
  }

  function sections() {
    return [buildFutures(), buildOptions(), buildIndexOptions()];
  }

  function applyFacets(sectionID, facets) {
    const next = {
      futures: settings.futures.slice(),
      options: settings.options.slice(),
      indexOptions: settings.indexOptions.slice(),
      optionSide: settings.optionSide,
      optionMonth: settings.optionMonth
    };
    if (sectionID === contract.SECTION.options) {
      if (facets[contract.FACET.underlyings]) {
        next.options = contract.ordered(facets[contract.FACET.underlyings], contract.OPTIONS_CATALOG);
      }
      if (facets[contract.FACET.side] && facets[contract.FACET.side][0]) {
        next.optionSide = facets[contract.FACET.side][0];
      }
      if (facets[contract.FACET.month]) {
        next.optionMonth = facets[contract.FACET.month][0] || null;
      }
    } else if (sectionID === contract.SECTION.indexOptions) {
      if (facets[contract.FACET.underlyings]) {
        next.indexOptions = contract.ordered(
          facets[contract.FACET.underlyings], contract.INDEX_OPTIONS_CATALOG
        );
      }
      if (facets[contract.FACET.side] && facets[contract.FACET.side][0]) {
        next.optionSide = facets[contract.FACET.side][0];
      }
      if (facets[contract.FACET.month]) {
        next.optionMonth = facets[contract.FACET.month][0] || null;
      }
    } else if (facets[contract.FACET.underlyings]) {
      next.futures = contract.ordered(facets[contract.FACET.underlyings], contract.FUTURES_CATALOG);
    }
    if (!next.futures.length) next.futures = settings.futures;
    if (!next.options.length) next.options = settings.options;
    if (!next.indexOptions.length) next.indexOptions = settings.indexOptions;
    settings = next;
    contract.saveSettings(storage, settings);
    built = { futures: null, options: null, indexOptions: null };
  }

  function resetFacets(sectionID) {
    if (sectionID === contract.SECTION.options) {
      applyFacets(sectionID, {
        [contract.FACET.underlyings]: contract.DEFAULT_OPTIONS,
        [contract.FACET.side]: ['call'],
        [contract.FACET.month]: ['']
      });
    } else if (sectionID === contract.SECTION.indexOptions) {
      applyFacets(sectionID, {
        [contract.FACET.underlyings]: contract.DEFAULT_INDEX_OPTIONS,
        [contract.FACET.side]: ['call'],
        [contract.FACET.month]: ['']
      });
    } else {
      applyFacets(sectionID, { [contract.FACET.underlyings]: contract.DEFAULT_FUTURES });
    }
  }

  return {
    refresh,
    refreshFutures,
    refreshOptions,
    refreshIndexOptions,
    sections,
    applyFacets,
    resetFacets,
    getSettings: () => settings,
    nextFuturesDelay() {
      const wait = snapshot && snapshot.nextRefreshMs;
      return typeof wait === 'number' && Number.isFinite(wait) ? Math.max(500, wait) : 15000;
    },
    optionsInterval: OPTIONS_INTERVAL,
    indexOptionsInterval: OPTIONS_INTERVAL
  };
}

module.exports = { createBoard };

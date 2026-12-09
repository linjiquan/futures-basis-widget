const SPOT = /^(?:sh000016|sh000300|sh000905|sh000852)$/;
const CFFEX = /^(?:IH|IF|IC|IM)\d{2}(?:0[1-9]|1[0-2])$/;
const DCE = /^[IM]\d{2}(?:0[1-9]|1[0-2])$/;
const ZONE_OFFSET = 8 * 3600000;
const HOLIDAY_ORIGINS = [
  'https://fastly.jsdelivr.net/gh/NateScarlet/holiday-cn@master',
  'https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master',
  'https://gcore.jsdelivr.net/gh/NateScarlet/holiday-cn@master',
  'https://raw.githubusercontent.com/NateScarlet/holiday-cn/master',
];

const LEGACY_LABELS = {
  0xbacf: '合', 0xd4bc: '约', 0xb4fa: '代', 0xc2eb: '码',
  0xbdf1: '今', 0xcad5: '收', 0xc5cc: '盘', 0xc7b0: '前',
  0xbde1: '结', 0xcbe3: '算', 0xccfa: '铁', 0xbff3: '矿',
  0xcaaf: '石', 0xb6b9: '豆', 0xc6c9: '粕',
};

function legacyText(value) {
  if (typeof value === 'string') return value;
  if (!value) return '';
  const bytes = new Uint8Array(value);
  if (typeof TextDecoder !== 'undefined') {
    try {
      return new TextDecoder('gb18030').decode(bytes);
    } catch (_) {
      // Some Mini Program runtimes do not provide this encoding.
    }
  }
  // The formats use ASCII identifiers and delimiters. Keep only the Chinese
  // labels we validate, and consume complete multibyte characters.
  let result = '';
  for (let i = 0; i < bytes.length; i++) {
    const lead = bytes[i];
    const next = bytes[i + 1];
    if (lead <= 0x7f) {
      result += String.fromCharCode(lead);
    } else if (lead >= 0x81 && lead <= 0xfe && next >= 0x40 && next <= 0xfe && next !== 0x7f) {
      result += LEGACY_LABELS[(lead << 8) | next] || '\ufffd';
      i++;
    } else {
      result += '\ufffd';
      if (lead >= 0x81 && lead <= 0xfe && next >= 0x30 && next <= 0x39
          && bytes[i + 2] >= 0x81 && bytes[i + 2] <= 0xfe
          && bytes[i + 3] >= 0x30 && bytes[i + 3] <= 0x39) i += 3;
    }
  }
  return result;
}

function dateText(stamp) {
  const date = new Date(stamp + ZONE_OFFSET);
  return Number.isFinite(date.getTime()) ? date.toISOString().slice(0, 10) : '';
}

function timeText(stamp) {
  return new Date(stamp + ZONE_OFFSET).toISOString().slice(11, 19);
}

function timestamp(day, clock = '00:00:00') {
  if (typeof day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(day)
      || !/^(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d$/.test(clock)) return NaN;
  const stamp = Date.parse(day + 'T' + clock + '+08:00');
  return dateText(stamp) === day ? stamp : NaN;
}

function compactDay(day) {
  return day.slice(0, 4) + '-' + day.slice(4, 6) + '-' + day.slice(6, 8);
}

function compactClock(value) {
  const clock = String(value).padStart(6, '0');
  return /^\d{6}$/.test(clock)
    ? clock.slice(0, 2) + ':' + clock.slice(2, 4) + ':' + clock.slice(4, 6)
    : '';
}

function compactStamp(value) {
  const text = String(value);
  return /^\d{14}$/.test(text) ? timestamp(compactDay(text), compactClock(text.slice(8))) : NaN;
}

function positive(value) {
  if (typeof value !== 'number' && typeof value !== 'string') return null;
  const number = Number(value);
  return Number.isFinite(number) && number > 0 ? number : null;
}

function epochMs(value) {
  const seconds = positive(value);
  return Number.isSafeInteger(seconds) && dateText(seconds * 1000) ? seconds * 1000 : NaN;
}

function quote(price, previous, stamp, source) {
  const latest = positive(price);
  return latest !== null && Number.isFinite(stamp)
    ? { price: latest, previous: positive(previous), stamp, source }
    : null;
}

function validSymbols(symbols, pattern) {
  return Array.isArray(symbols)
    ? [...new Set(symbols.filter((symbol) => typeof symbol === 'string' && pattern.test(symbol)))]
    : [];
}

function parseTencent(data, symbols) {
  const result = {};
  const wanted = new Set(symbols);
  const rows = /\bv_(sh\d{6})\s*=\s*"([^"\r\n]*)"/g;
  const text = legacyText(data);
  let match;
  while ((match = rows.exec(text)) !== null) {
    const code = match[1];
    const fields = match[2].split('~');
    if (!wanted.has(code) || fields[2] !== code.slice(2)) continue;
    const row = quote(fields[3], fields[4], compactStamp(fields[30]), '腾讯');
    if (row) result[code] = row;
  }
  return result;
}

function parseDceSina(fields, code, options) {
  const name = code[0] === 'I' ? '铁矿石' : '豆粕';
  if (fields[0] !== name + code.slice(1)) return null;
  const clock = compactClock(fields[1]);
  const reportedDay = fields[17];
  if (!Number.isFinite(timestamp(reportedDay, clock))) return null;
  if (options.closeDay) {
    const close = positive(fields[5]);
    if (reportedDay !== options.closeDay || clock < '15:00:00' || clock >= '21:00:00'
        || close === null || close !== positive(fields[8])) return null;
    return quote(close, fields[10], timestamp(options.closeDay, '15:00:00'), '新浪日盘收盘');
  }
  const isNight = clock >= '21:00:00' && clock <= '23:00:00';
  const calendarDay = isNight && options.sessionDay && reportedDay === options.tradeDay
    ? options.sessionDay : reportedDay;
  return quote(fields[8], fields[10], timestamp(calendarDay, clock), '新浪');
}

function parseSina(data, symbols, options) {
  const result = {};
  const wanted = new Set(symbols);
  const rows = /\bhq_str_(?:nf_)?(sh\d{6}|[A-Z]{1,2}\d{4})\s*=\s*"([^"\r\n]*)"/g;
  const text = legacyText(data);
  let match;
  while ((match = rows.exec(text)) !== null) {
    const code = match[1];
    if (!wanted.has(code)) continue;
    const fields = match[2].split(',');
    if (options.market === 'DCE') {
      const row = parseDceSina(fields, code, options);
      if (row) result[code] = row;
      continue;
    }
    const future = CFFEX.test(code);
    const stamp = timestamp(fields[future ? 36 : 30], fields[future ? 37 : 31] || '');
    if (options.closeDay && stamp !== timestamp(options.closeDay, '15:00:00')) continue;
    const source = options.closeDay && future ? '新浪收盘快照' : '新浪';
    const row = quote(fields[3], fields[future ? 14 : 2], stamp, source);
    if (row) result[code] = row;
  }
  return result;
}

function parseEastMoney(data, market, symbols, closeDay) {
  const quotes = {};
  const listed = new Set();
  const rows = data && Array.isArray(data.list) ? data.list : [];
  const wanted = new Set(symbols);
  const dce = market === 'DCE';
  for (const row of rows) {
    if (!row || typeof row.dm !== 'string') continue;
    const code = row.dm.toUpperCase();
    const providerCode = dce ? code.toLowerCase() : code;
    if (!(dce ? DCE : CFFEX).test(code) || row.uid !== market + '|' + providerCode) continue;
    listed.add(code);
    if (!wanted.has(code)) continue;
    const updated = epochMs(row.utime);
    if (!Number.isFinite(updated)) continue;
    const clock = compactClock(row.jysj);
    if ((dce || closeDay) && clock !== timeText(updated)) continue;
    if (!closeDay) {
      const latest = quote(row.p, row.zjsj, updated, '东方财富');
      if (latest) quotes[code] = latest;
      continue;
    }
    const closeStamp = timestamp(closeDay, '15:00:00');
    const close = positive(row.rp);
    if (epochMs(row.spsj) !== closeStamp || dateText(updated) !== closeDay || updated < closeStamp
        || (dce && clock >= '21:00:00') || close === null || close !== positive(row.p)) continue;
    quotes[code] = quote(close, row.zjsj, closeStamp, dce ? '东方财富日盘收盘' : '东方财富收盘快照');
  }
  const complete = listed.size > 0 && data && Number(data.total) === rows.length;
  return { quotes, listed: [...listed], complete: Boolean(complete) };
}

function parseIndexLunch(root, symbol, day) {
  const payload = root && root.data && root.data[symbol];
  const series = payload && payload.data;
  const compact = day.replace(/-/g, '');
  if (!series || String(series.date) !== compact || !Array.isArray(series.data)) return null;
  const snap = payload.qt && payload.qt[symbol];
  const previous = Array.isArray(snap) && String(snap[2]) === symbol.slice(2)
      && String(snap[30]).slice(0, 8) === compact ? snap[4] : null;
  for (let i = series.data.length - 1; i >= 0; i--) {
    const fields = String(series.data[i]).trim().split(/\s+/);
    if (fields[0] === '1130') return quote(fields[1], previous, timestamp(day, '11:30:00'), '腾讯午盘分时');
  }
  return null;
}

function parseIndexClose(root, symbol, day, previousDay, nowMs) {
  const series = root && root.data && root.data[symbol];
  if (!series) return null;
  const rows = series.day || series.qfqday;
  if (!Array.isArray(rows)) return null;
  const bars = {};
  for (const row of rows) {
    if (Array.isArray(row) && (row[0] === day || row[0] === previousDay)) bars[row[0]] = positive(row[2]);
  }
  const close = bars[day];
  let previous = bars[previousDay];
  const closeStamp = timestamp(day, '15:00:00');
  if (nowMs < timestamp(day, '15:02:00')) return null;
  if (dateText(nowMs) === day) {
    const tick = series.qt && series.qt[symbol];
    if (!Array.isArray(tick) || String(tick[2]) !== symbol.slice(2)) return null;
    const stamp = compactStamp(tick[30]);
    const last = positive(tick[3]);
    if (dateText(stamp) !== day || stamp < closeStamp || !close || !last || Math.abs(close - last) > 0.011) return null;
    previous = previous || positive(tick[4]);
  }
  return quote(close, previous, closeStamp, '腾讯日线');
}

function parseContracts(data, day) {
  const result = {};
  const text = legacyText(data);
  if (text.includes('\0') || /<!DOCTYPE/i.test(text)) return result;
  const rows = /<INDEX>([\s\S]*?)<\/INDEX>/g;
  const tradeDay = day.replace(/-/g, '');
  let match;
  while ((match = rows.exec(text)) !== null) {
    const code = /<INSTRUMENT_ID>\s*([A-Z0-9]+)\s*<\/INSTRUMENT_ID>/.exec(match[1]);
    const listedDay = /<TRADING_DAY>\s*(\d{8})\s*<\/TRADING_DAY>/.exec(match[1]);
    const expiry = /<END_TRADING_DAY>\s*(\d{8})\s*<\/END_TRADING_DAY>/.exec(match[1]);
    if (!code || !CFFEX.test(code[1]) || !listedDay || listedDay[1] !== tradeDay || !expiry) continue;
    const expiryDay = compactDay(expiry[1]);
    if (Number.isFinite(timestamp(expiryDay)) && expiryDay >= day) result[code[1]] = expiryDay;
  }
  return result;
}

function parseFuturesCloses(data, day) {
  const result = {};
  const lines = legacyText(data).split(/\r?\n/);
  const cells = (line) => line.split(',').map((cell) => cell.trim().replace(/^\ufeff|"$/g, '').replace(/^"/, ''));
  const names = cells(lines[0]);
  const codeColumn = names.indexOf('合约代码');
  const closeColumn = names.indexOf('今收盘');
  const previousColumn = names.indexOf('前结算');
  if (codeColumn < 0 || closeColumn < 0) return result;
  const stamp = timestamp(day, '15:00:00');
  for (const line of lines.slice(1)) {
    const fields = cells(line);
    const code = fields[codeColumn];
    if (!CFFEX.test(code || '')) continue;
    const price = positive(fields[closeColumn]);
    const previous = positive(fields[previousColumn]);
    if (price !== null || previous !== null) result[code] = { price, previous, stamp, source: '中金所日行情' };
  }
  return result;
}

function parseHolidays(data, year) {
  if (!data || data.year !== year || !Array.isArray(data.days)) return [];
  const start = (year - 1) + '-12-29';
  const end = year + '-12-31';
  return [...new Set(data.days.filter((entry) => entry && entry.isOffDay === true
    && Number.isFinite(timestamp(entry.date)) && entry.date >= start && entry.date <= end)
    .map((entry) => entry.date))].sort();
}

function cffexUrl(action, day) {
  const compact = day.replace(/-/g, '');
  const folder = compact.slice(0, 6) + '/' + compact.slice(6);
  const base = 'https://www.cffex.com.cn/sj/';
  return action === 'contracts'
    ? base + 'jycs/' + folder + '/index.xml'
    : base + 'hqsj/rtj/' + folder + '/' + compact + '_1.csv';
}

function createSources(wx, { cloudEnv, cloudFunction = 'quotes' } = {}) {
  let sinaRetryAfter = 0;
  const marketRequests = {};

  function request(url, legacy = false) {
    return new Promise((resolve, reject) => {
      wx.request({
        url,
        method: 'GET',
        timeout: 5000,
        dataType: legacy ? 'text' : 'json',
        responseType: legacy ? 'arraybuffer' : 'text',
        success(response) {
          if (response.statusCode < 200 || response.statusCode >= 300) {
            reject(response.statusCode);
            return;
          }
          resolve(response.data);
        },
        fail: reject,
      });
    });
  }

  async function json(url) {
    const data = await request(url);
    return typeof data === 'string' ? JSON.parse(data) : data;
  }

  function cloud(action, params) {
    if (!cloudEnv || !wx.cloud || typeof wx.cloud.callFunction !== 'function') return Promise.resolve(null);
    return new Promise((resolve) => {
      const timer = setTimeout(() => resolve(null), 6000);
      function finish(result) {
        clearTimeout(timer);
        resolve(result);
      }
      try {
        wx.cloud.callFunction({
          name: cloudFunction,
          config: { env: cloudEnv },
          data: { action, ...params },
          success(response) {
            const result = response && response.result;
            finish(result && result.ok && typeof result.text === 'string' ? result.text : null);
          },
          fail() { finish(null); },
        });
      } catch (_) {
        finish(null);
      }
    });
  }

  async function cffex(action, day, parse) {
    if (!Number.isFinite(timestamp(day))) return {};
    const relayed = await cloud(action, { day });
    if (relayed !== null) {
      const rows = parse(relayed, day);
      if (Object.keys(rows).length) return rows;
    }
    try {
      return parse(await request(cffexUrl(action, day), true), day);
    } catch (_) {
      return {};
    }
  }

  return {
    async tencent(symbols) {
      const codes = validSymbols(symbols, SPOT);
      if (!codes.length) return {};
      try {
        return parseTencent(await request('https://qt.gtimg.cn/q=' + codes.join(','), true), codes);
      } catch (_) {
        return {};
      }
    },

    async sina(symbols, options = {}) {
      const allowed = options.market === 'DCE' ? DCE
        : /^(?:sh000016|sh000300|sh000905|sh000852|(?:IH|IF|IC|IM)\d{2}(?:0[1-9]|1[0-2]))$/;
      const codes = validSymbols(symbols, allowed);
      if (!codes.length) return {};
      const names = codes.map((code) => SPOT.test(code) ? code : 'nf_' + code);
      const relayed = await cloud('sina', { names });
      if (relayed !== null) {
        const rows = parseSina(relayed, codes, options);
        if (Object.keys(rows).length) return rows;
      }
      if (Date.now() < sinaRetryAfter) return {};
      try {
        return parseSina(await request('https://hq.sinajs.cn/list=' + names.join(','), true), codes, options);
      } catch (error) {
        if (error === 403) sinaRetryAfter = Date.now() + 300000;
        return {};
      }
    },

    async eastMoney(market, symbols, closeDay) {
      if (market !== 'CFFEX' && market !== 'DCE') return { quotes: {}, listed: [], complete: false };
      const dce = market === 'DCE';
      const url = 'https://futsseapi.eastmoney.com/list/' + market
        + '?orderBy=dm&sort=asc&pageSize=' + (dce ? '500' : '120') + '&pageIndex=0';
      try {
        if (!marketRequests[market]) {
          marketRequests[market] = json(url).finally(() => { delete marketRequests[market]; });
        }
        return parseEastMoney(await marketRequests[market], market, validSymbols(symbols, dce ? DCE : CFFEX), closeDay);
      } catch (_) {
        return { quotes: {}, listed: [], complete: false };
      }
    },

    async indexLunch(symbol, day) {
      if (!SPOT.test(symbol) || !Number.isFinite(timestamp(day))) return null;
      try {
        return parseIndexLunch(await json('https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=' + symbol), symbol, day);
      } catch (_) {
        return null;
      }
    },

    async indexClose(symbol, day, previousDay, nowMs = Date.now()) {
      if (!SPOT.test(symbol) || !Number.isFinite(timestamp(day)) || !Number.isFinite(timestamp(previousDay))) return null;
      const url = 'https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=' + symbol
        + ',day,' + previousDay + ',' + day + ',4,qfq';
      try {
        return parseIndexClose(await json(url), symbol, day, previousDay, nowMs);
      } catch (_) {
        return null;
      }
    },

    futuresCloses(day) {
      return cffex('futuresCloses', day, parseFuturesCloses);
    },

    contracts(day) {
      return cffex('contracts', day, parseContracts);
    },

    async holidays(year) {
      if (!Number.isInteger(year) || year < 2000 || year > 2100) return [];
      for (const origin of HOLIDAY_ORIGINS) {
        try {
          const days = parseHolidays(await json(origin + '/' + year + '.json'), year);
          if (days.length) return days;
        } catch (_) {
          // Try the other host for the same calendar data.
        }
      }
      return [];
    },
  };
}

module.exports = { createSources };

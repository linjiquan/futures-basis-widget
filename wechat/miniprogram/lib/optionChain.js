// 东财 ETF 期权链客户端（对应 macos/Sources/OptionChainClient.swift）。
// 关键点：spt=9 只返回认购链，认沽链必须单独拉 spt=10；
// 单域名被限流时轮换 push2 镜像，否则个别标的会整组从表格里消失。

const optionMath = require('./optionMath');

const HOSTS = ['push2.eastmoney.com', '33.push2.eastmoney.com', '80.push2.eastmoney.com'];
const FIELDS = 'f2,f3,f5,f12,f14,f108,f161,f334,f339';

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

function ascii(data) {
  if (typeof data === 'string') return data;
  if (!data) return '';
  const bytes = new Uint8Array(data);
  let text = '';
  for (let i = 0; i < bytes.length; i++) {
    text += bytes[i] <= 0x7f ? String.fromCharCode(bytes[i]) : '?';
  }
  return text;
}

function numeric(value) {
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'string' && value.trim() !== '') {
    const parsed = Number(value);
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

function parseSide(name) {
  if (name.indexOf('购') >= 0) return 'call';
  if (name.indexOf('沽') >= 0) return 'put';
  return null;
}

function parseMonth(name) {
  const marker = name.search(/[购沽]/);
  if (marker < 0) return null;
  const digits = /^\d+/.exec(name.slice(marker + 1));
  if (!digits) return null;
  const month = Number(digits[0]);
  return month >= 1 && month <= 12 ? month : null;
}

function entries(diff) {
  if (!diff) return [];
  if (Array.isArray(diff)) return diff;
  return Object.keys(diff).map(key => diff[key]);
}

function secidFor(id) {
  return (String(id).indexOf('15') === 0 ? '0.' : '1.') + id;
}

function createOptionChain(wx) {
  function request(options) {
    return new Promise((resolve, reject) => {
      wx.request({
        url: options.url,
        method: 'GET',
        timeout: 8000,
        dataType: options.legacy ? 'text' : 'json',
        responseType: options.legacy ? 'arraybuffer' : 'text',
        header: options.header || {},
        success(response) {
          if (response.statusCode < 200 || response.statusCode >= 300) {
            reject(response.statusCode);
            return;
          }
          resolve(response.data);
        },
        fail: reject
      });
    });
  }

  async function chain(secid, spt, host) {
    const url = 'https://' + host + '/api/qt/slist/get?spt=' + spt
      + '&fltt=2&invt=2&fields=' + FIELDS
      + '&secid=' + encodeURIComponent(secid) + '&pn=1&pz=200';
    const raw = await request({ url, header: { Referer: 'https://quote.eastmoney.com/' } });
    const root = typeof raw === 'string' ? JSON.parse(raw) : raw;
    const payload = root && root.data;
    if (!payload) throw new Error('期权行情接口返回异常');
    const rows = entries(payload.diff);
    if (!rows.length) throw new Error('期权行情暂无数据');

    let spot = null;
    const premiums = {};
    const contracts = [];
    for (const item of rows) {
      if (!item) continue;
      const name = typeof item.f14 === 'string' ? item.f14 : '';
      const code = typeof item.f12 === 'string' ? item.f12 : '';
      const side = parseSide(name);
      if (!code || !side) continue;
      if (spot === null) spot = numeric(item.f334);
      const strike = numeric(item.f161);
      if (!(strike > 0)) continue;
      const premium = numeric(item.f2) || 0;
      premiums[code] = premium;
      const month = parseMonth(name);
      if (!month) continue;
      contracts.push({
        code,
        name,
        side,
        strike,
        month,
        monthLabel: month + '月',
        expiry: optionMath.expiryForMonth(month).getTime(),
        premium,
        changePct: numeric(item.f3),
        volume: numeric(item.f5) || 0,
        openInterest: numeric(item.f108) || 0,
        pairedCode: typeof item.f339 === 'string' ? item.f339 : null
      });
    }
    if (!(spot > 0) || !contracts.length) throw new Error('期权行情暂无数据');
    // 同档对手盘代码只在对手链里有报价时才保留
    for (const contract of contracts) {
      if (contract.pairedCode && premiums[contract.pairedCode] === undefined) contract.pairedCode = null;
    }
    return { spot, contracts };
  }

  async function chainWithRetry(secid, spt) {
    let lastError = new Error('期权行情暂无数据');
    for (let attempt = 0; attempt < HOSTS.length; attempt++) {
      if (attempt > 0) await sleep(600 * attempt);
      try {
        return await chain(secid, spt, HOSTS[attempt]);
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError;
  }

  async function changePct(code) {
    const prefix = String(code).indexOf('15') === 0 ? 'sz' : 'sh';
    try {
      const text = ascii(await request({ url: 'https://qt.gtimg.cn/q=' + prefix + code, legacy: true }));
      const parts = text.split('~');
      if (parts.length <= 32) return null;
      return numeric(parts[32]);
    } catch (error) {
      return null;
    }
  }

  return {
    secidFor,

    async fetch(id) {
      const secid = secidFor(id);
      const calls = await chainWithRetry(secid, 9);
      let puts = null;
      try {
        puts = await chainWithRetry(secid, 10);
      } catch (error) {
        puts = null;
      }
      const spotChangePct = await changePct(id);
      const contracts = calls.contracts.concat(puts ? puts.contracts : []);
      return {
        spot: calls.spot || (puts ? puts.spot : 0),
        spotChangePct,
        contracts,
        missingPuts: puts === null
      };
    }
  };
}

module.exports = { createOptionChain };

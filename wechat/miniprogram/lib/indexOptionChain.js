// 股指期权数据源：东财期权链（secid 直接用标的指数），
// 与 macos/Sources/IndexOptionClient.swift 同构。
//
// 中金所官网只提供 http 文本文件，小程序真机/发布版要求 https + 合法域名，走不通；
// 东财把中金所期权放在指数 secid 下（IO=1.000300、MO=1.000852、HO=1.000016），
// 走 https 且与 ETF 期权同一套接口，口径完全一致。

const optionMath = require('./optionMath');

const FIELDS = 'f2,f3,f5,f12,f14,f108,f161,f334,f339';
const HOSTS = ['push2.eastmoney.com', '33.push2.eastmoney.com', '80.push2.eastmoney.com'];

// 品种 → 标的指数 secid
const SPOT_SECIDS = {
  IO: '1.000300',
  MO: '1.000852',
  HO: '1.000016'
};

// 品种 → 标的指数（腾讯行情，只用来取现价与涨跌幅）
const INDEX_QUOTES = {
  IO: 'sh000300',
  MO: 'sh000852',
  HO: 'sh000016'
};

function numeric(value) {
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'string' && value.trim() !== '') {
    const parsed = Number(value);
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

function sideOf(name) {
  if (name.indexOf('购') >= 0) return 'call';
  if (name.indexOf('沽') >= 0) return 'put';
  return null;
}

// 名称形如「沪深300购27年1月3500」：购/沽之后是两位年份 + 年 + 月份 + 月
function monthOf(name) {
  const marker = name.search(/[购沽]/);
  if (marker < 0) return null;
  const rest = name.slice(marker + 1);
  const found = /^(\d{2})年(\d{1,2})月/.exec(rest);
  if (!found) return null;
  const year = Number(found[1]);
  const month = Number(found[2]);
  if (!(month >= 1 && month <= 12)) return null;
  // 中金所股指期权到期日：到期月的第三个星期五
  return {
    label: String(year).padStart(2, '0') + String(month).padStart(2, '0'),
    expiry: optionMath.thirdFriday(2000 + year, month).getTime()
  };
}

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

function createIndexOptionChain(wx) {
  function request(url) {
    return new Promise((resolve, reject) => {
      wx.request({
        url,
        method: 'GET',
        timeout: 10000,
        dataType: 'json',
        header: { Referer: 'https://quote.eastmoney.com/' },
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

  async function fetchOnce(secid, spt, host) {
    const query = [
      'spt=' + spt,
      'fltt=2',
      'invt=2',
      'fields=' + FIELDS,
      'secid=' + encodeURIComponent(secid),
      'pn=1',
      'pz=400'
    ].join('&');
    const root = await request('https://' + host + '/api/qt/slist/get?' + query);
    const diff = root && root.data && root.data.diff;
    if (!diff) throw new Error('股指期权接口返回异常');

    let spot = null;
    const contracts = [];

    for (const key of Object.keys(diff)) {
      const item = diff[key];
      const code = item.f12 || '';
      const name = item.f14 || '';
      const side = sideOf(name);
      if (!code || !side) continue;
      if (spot === null) spot = numeric(item.f334);
      const strike = numeric(item.f161);
      const premium = numeric(item.f2);
      const month = monthOf(name);
      if (!(strike > 0) || premium === null || !month) continue;
      contracts.push({
        code,
        // 展示用「2701认购3500」，比东财全称更省列宽
        name: month.label + (side === 'call' ? '认购' : '认沽') + Math.round(strike),
        side,
        strike,
        expiry: month.expiry,
        monthLabel: month.label,
        premium,
        changePct: numeric(item.f3),
        volume: numeric(item.f5) || 0,
        openInterest: numeric(item.f108) || 0,
        pairedCode: item.f339 || null,
        strikeScale: 1,
        premiumDigits: 1,
        priceDigits: 1
      });
    }

    if (spot === null || !contracts.length) throw new Error('股指期权暂无数据');
    return { spot, contracts };
  }

  // 单域名被限流时换镜像入口重试
  async function fetchChain(secid, spt) {
    let lastError = new Error('股指期权暂无数据');
    for (let i = 0; i < HOSTS.length; i++) {
      if (i > 0) await sleep(400 * i);
      try {
        return await fetchOnce(secid, spt, HOSTS[i]);
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError;
  }

  // 标的指数现价与涨跌幅（腾讯行情，返回体是 GBK，但只取数值字段）
  async function indexQuote(product) {
    const code = INDEX_QUOTES[product];
    if (!code) throw new Error('暂不支持该股指期权品种');
    const data = await request('https://qt.gtimg.cn/q=' + code);
    const body = typeof data === 'string' ? data : JSON.stringify(data);
    const parts = body.split('~');
    if (parts.length <= 32) throw new Error('指数行情接口返回异常');
    const price = numeric(parts[3]);
    if (!(price > 0)) throw new Error('指数行情暂无数据');
    return { price, changePct: numeric(parts[32]) };
  }

  return {
    async fetch(product) {
      const secid = SPOT_SECIDS[product];
      if (!secid) throw new Error('暂不支持该股指期权品种');
      const calls = await fetchChain(secid, 9);
      let puts = null;
      try {
        puts = await fetchChain(secid, 10);
      } catch (error) {
        puts = null;
      }
      const merged = calls.contracts.concat(puts ? puts.contracts : []);
      if (!merged.length) throw new Error('股指期权暂无数据');

      // 认购链与认沽链是两次请求，同档配对必须在合并后再判定；
      // 东财没给配对时，用「同月同档反向」的合约代码兜底
      const codes = {};
      for (const contract of merged) codes[contract.code] = true;
      for (const contract of merged) {
        const mirror = contract.code.replace(
          contract.side === 'call' ? '-C-' : '-P-',
          contract.side === 'call' ? '-P-' : '-C-'
        );
        const paired = contract.pairedCode && codes[contract.pairedCode]
          ? contract.pairedCode
          : (codes[mirror] ? mirror : null);
        contract.pairedCode = paired;
      }

      // 合约链只带标的现价，指数涨跌幅取腾讯行情
      let quote = null;
      try {
        quote = await indexQuote(product);
      } catch (error) {
        quote = null;
      }
      return {
        spot: quote ? quote.price : calls.spot,
        spotChangePct: quote ? quote.changePct : null,
        contracts: merged,
        // 认沽链失败时认沽/认购+认沽视图会缺一半数据，由上层在状态里体现
        missingPuts: puts === null
      };
    }
  };
}

module.exports = { createIndexOptionChain };

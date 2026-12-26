// 中金所股指期权客户端（对应 macos/Sources/CffexOptionClient.swift）。
// 官方只提供 http 文本文件（每行一个合约），标的指数现价取腾讯行情，
// 与 ETF 期权使用同一套口径。

const optionMath = require('./optionMath');

// 品种 → 标的指数（腾讯行情代码）
const SPOT_CODES = {
  IO: 'sh000300',
  MO: 'sh000852',
  HO: 'sh000016'
};

function asText(data) {
  if (typeof data === 'string') return data;
  if (!data) return '';
  // 合约文件是纯 ASCII，按字节直读即可
  const bytes = new Uint8Array(data);
  let text = '';
  for (let i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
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

function createIndexOptionChain(wx) {
  function request(options) {
    return new Promise((resolve, reject) => {
      wx.request({
        url: options.url,
        method: 'GET',
        timeout: 10000,
        dataType: 'text',
        responseType: 'text',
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

  // 中金所静态文件对无 UA / 无 Referer 的请求返回空内容
  async function contracts(product, now) {
    const text = asText(await request({
      url: 'http://www.cffex.com.cn/quote_' + product + '.txt',
      header: {
        'User-Agent': 'Mozilla/5.0',
        Referer: 'https://www.cffex.com.cn/'
      }
    }));

    const today = optionMath.shanghaiStartOfDay(now);
    const found = [];
    for (const line of text.split(/\r?\n/)) {
      // instrument,position,volume,lastprice,updown,bprice,bamount,sprice,samount
      if (line.indexOf(product) !== 0) continue;
      const fields = line.split(',');
      if (fields.length < 5) continue;
      // instrument 拆成 品种(2位) + YYMM(4位) + C/P + 行权价
      const parts = fields[0].split('-');
      if (parts.length !== 3 || (parts[1] !== 'C' && parts[1] !== 'P')) continue;
      const month = parts[0].slice(product.length);
      if (!/^\d{4}$/.test(month)) continue;
      const year = 2000 + Number(month.slice(0, 2));
      const monthOfYear = Number(month.slice(2));
      if (!(monthOfYear >= 1 && monthOfYear <= 12)) continue;
      // 股指期权是到期月第三个星期五，早于今天的合约直接跳过
      const expiry = optionMath.thirdFriday(year, monthOfYear).getTime();
      if (expiry < today) continue;
      const strike = numeric(parts[2]);
      const premium = numeric(fields[3]);
      if (!(strike > 0) || premium === null) continue;

      const updown = numeric(fields[4]) || 0;
      const previous = premium - updown;
      const call = parts[1] === 'C';
      found.push({
        code: fields[0],
        name: month + (call ? '认购' : '认沽') + parts[2],
        side: call ? 'call' : 'put',
        strike,
        expiry,
        monthLabel: month,
        premium,
        changePct: previous > 0 ? updown / previous * 100 : null,
        volume: numeric(fields[2]) || 0,
        openInterest: numeric(fields[1]) || 0,
        pairedCode: null,
        strikeScale: 1,
        premiumDigits: 1,
        priceDigits: 1
      });
    }

    // 中金所文件里没有同档配对字段，用「同月同档反向」自行拼出来
    const codes = {};
    for (const item of found) codes[item.code] = true;
    for (const item of found) {
      const call = item.side === 'call';
      const mirror = item.code.replace(call ? '-C-' : '-P-', call ? '-P-' : '-C-');
      item.pairedCode = codes[mirror] ? mirror : null;
    }
    return found;
  }

  async function spot(product) {
    const code = SPOT_CODES[product];
    if (!code) throw new Error('暂不支持该股指期权品种');
    const text = asText(await request({ url: 'https://qt.gtimg.cn/q=' + code }));
    // 返回体是 GBK，但只取数值字段，按文本处理不影响数字
    const parts = text.split('~');
    if (parts.length <= 32) throw new Error('指数行情接口返回异常');
    const price = numeric(parts[3]);
    if (!(price > 0)) throw new Error('指数行情暂无数据');
    return { price, changePct: numeric(parts[32]) };
  }

  return {
    async fetch(product) {
      const list = await contracts(product, Date.now());
      if (!list.length) throw new Error('股指期权暂无数据');
      const quote = await spot(product);
      return {
        spot: quote.price,
        spotChangePct: quote.changePct,
        contracts: list
      };
    }
  };
}

module.exports = { createIndexOptionChain };

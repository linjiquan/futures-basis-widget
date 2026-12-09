const assert = require('node:assert/strict');
const test = require('node:test');
const { createSources } = require('../miniprogram/lib/sources');
const relay = require('../cloudfunctions/quotes');

const DAY = '2026-12-08';
const CLOSE = Date.parse(`${DAY}T15:00:00+08:00`);

function mockWx(routes) {
  return {
    request(options) {
      const response = routes.find(([part]) => options.url.includes(part));
      if (response) options.success({ statusCode: response[2] || 200, data: response[1] });
      else options.fail(new Error('Unexpected request ' + options.url));
    }
  };
}

test('Tencent and Eastmoney keep source price and timestamp on the same quote', async () => {
  const fields = Array(31).fill('');
  fields[2] = '000852';
  fields[3] = '6175.06';
  fields[4] = '6140';
  fields[30] = '20261208150000';
  const encoded = Buffer.from(`v_sh000852="${fields.join('~')}";`);
  const sources = createSources(mockWx([
    ['qt.gtimg.cn', Uint8Array.from(encoded).buffer],
    ['list/CFFEX', {
      total: 2,
      list: [
        { dm: 'IM2612', uid: 'CFFEX|IM2612', p: 6172, zjsj: 5959.6, utime: CLOSE / 1000 },
        { dm: 'IM2701', uid: 'DCE|IM2701', p: 100, zjsj: 95, utime: CLOSE / 1000 }
      ]
    }]
  ]));

  assert.deepEqual(await sources.tencent(['sh000852']), {
    sh000852: { price: 6175.06, previous: 6140, stamp: CLOSE, source: '腾讯' }
  });
  const data = await sources.eastMoney('CFFEX', ['IM2612', 'IM2701']);
  assert.deepEqual(data.listed, ['IM2612']);
  assert.deepEqual(data.quotes, {
    IM2612: { price: 6172, previous: 5959.6, stamp: CLOSE, source: '东方财富' }
  });
});

test('CFFEX listing and daily files keep close and settlement fields distinct', async () => {
  const sources = createSources(mockWx([
    ['index.xml', '<DATA><INDEX><INSTRUMENT_ID>IM2612</INSTRUMENT_ID><TRADING_DAY>20261208</TRADING_DAY><END_TRADING_DAY>20261218</END_TRADING_DAY></INDEX></DATA>'],
    ['20261208_1.csv', '合约代码,今收盘,前结算,今结算\r\nIM2612,6172,5959.6,6156\r\n']
  ]));

  assert.deepEqual(await sources.contracts(DAY), { IM2612: '2026-12-18' });
  assert.deepEqual(await sources.futuresCloses(DAY), {
    IM2612: { price: 6172, previous: 5959.6, stamp: CLOSE, source: '中金所日行情' }
  });
});

test('cloud function rejects actions, symbols and dates outside its permitted routes', async () => {
  for (const request of [
    { action: 'proxy', url: 'http://example.com' },
    { action: 'sina', names: ['nf_IM2612,other'] },
    { action: 'contracts', day: '2026-02-31' }
  ]) {
    assert.equal((await relay.main(request)).ok, false);
  }
});

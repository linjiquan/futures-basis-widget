const assert = require('node:assert/strict');
const test = require('node:test');
const { createEngine } = require('../miniprogram/lib/engine');

const localTime = (day, clock) => Date.parse(`${day}T${clock}+08:00`);
const quote = (price, previous, stamp, source) => ({ price, previous, stamp, source });

function makeEngine(overrides, saved = new Map()) {
  const sources = Object.assign({
    contracts: async () => ({}),
    holidays: async () => [],
    tencent: async () => ({}),
    sina: async () => ({}),
    eastMoney: async () => ({ quotes: {}, listed: [], complete: false }),
    indexLunch: async () => null,
    indexClose: async () => null,
    futuresCloses: async () => ({})
  }, overrides);
  return createEngine(sources, {
    get: (key) => saved.get(key),
    set: (key, value) => saved.set(key, JSON.parse(JSON.stringify(value)))
  });
}

function contract(view, group, code) {
  return view.groups.find((item) => item.code === group).rows.find((item) => item.code === code);
}

test('index basis uses the paired index and the futures quote, then restores the saved pair', async () => {
  const day = '2026-12-09';
  const now = localTime(day, '10:01:00');
  const data = new Map();
  const engine = makeEngine({
    tencent: async (symbols) => {
      assert.deepEqual(symbols, ['sh000852']);
      return { sh000852: quote(5000, 4970, now - 10_000, '腾讯') };
    },
    sina: async () => ({ IM2612: quote(4950, 4930, now - 12_000, '新浪') })
  }, data);

  const current = await engine.refresh(['IM'], now);
  const item = contract(current, 'IM', 'IM2612');
  assert.equal(item.referencePrice, 5000);
  assert.equal(item.referenceSource, '腾讯');
  assert.equal(item.price, 4950);
  assert.equal(item.basis, 50);
  assert.equal(item.days, 9);
  assert.ok(Math.abs(item.annual - 50 / 5000 * 36500 / 9) < 1e-9);

  const resumed = makeEngine({}, data).snapshot(['IM'], now + 300_000);
  const saved = contract(resumed, 'IM', 'IM2612');
  assert.equal(saved.basis, 50);
  assert.equal(saved.stale, true);
});

test('an out-of-sync primary future falls back to the timestamp-matched backup', async () => {
  const now = localTime('2026-12-09', '10:01:30');
  const engine = makeEngine({
    tencent: async () => ({ sh000852: quote(5000, 4970, now, '腾讯') }),
    sina: async () => ({ IM2612: quote(4850, 4930, now - 61_000, '新浪') }),
    eastMoney: async (market) => {
      assert.equal(market, 'CFFEX');
      return { quotes: { IM2612: quote(4975, 4930, now - 2_000, '东方财富') }, listed: [], complete: false };
    }
  });

  const view = await engine.refresh(['IM'], now);
  const item = contract(view, 'IM', 'IM2612');
  assert.equal(item.source, '东方财富');
  assert.equal(item.basis, 25);
});

test('paired index close and official futures close produce a same-day closing basis', async () => {
  const day = '2026-12-08';
  const now = localTime(day, '17:00:00');
  const close = localTime(day, '15:00:00');
  const engine = makeEngine({
    indexClose: async (symbol, date) => {
      assert.equal(symbol, 'sh000852');
      assert.equal(date, day);
      return quote(6175.06, 6000, close, '腾讯日线');
    },
    futuresCloses: async (date) => {
      assert.equal(date, day);
      return { IM2612: quote(6172, 5959.6, close, '中金所日行情') };
    }
  });

  const item = contract(await engine.refresh(['IM'], now), 'IM', 'IM2612');
  assert.equal(item.source, '中金所日行情');
  assert.equal(item.days, 10);
  assert.ok(Math.abs(item.basis - 3.06) < 1e-9);
  assert.equal(item.stale, false);
});

test('direct mode recovers the same-day close if Sina and CFFEX files are unavailable', async () => {
  const day = '2026-12-09';
  const now = localTime(day, '16:10:00');
  const close = localTime(day, '15:00:00');
  const engine = makeEngine({
    indexClose: async () => quote(6115.92, 6175.06, close, '腾讯日线'),
    eastMoney: async (market, symbols, closeDay) => {
      assert.equal(market, 'CFFEX');
      assert.ok(symbols.includes('IM2612'));
      assert.equal(closeDay, day);
      return { quotes: { IM2612: quote(6104.6, 6156, close, '东方财富收盘快照') } };
    }
  });

  const item = contract(await engine.refresh(['IM'], now), 'IM', 'IM2612');
  assert.equal(item.source, '东方财富收盘快照');
  assert.ok(Math.abs(item.basis - 11.32) < 1e-9);
  assert.equal(item.stale, false);
});

test('non-trading day reuses the last trading day close via the backup feed', async () => {
  const tradingDay = '2026-12-18';
  const now = localTime('2026-12-20', '09:00:00');
  const close = localTime(tradingDay, '15:00:00');
  const engine = makeEngine({
    indexClose: async (symbol, date) => {
      assert.equal(symbol, 'sh000852');
      assert.equal(date, tradingDay);
      return quote(6130.16, 6210, close, '腾讯日线');
    },
    sina: async () => ({}),
    futuresCloses: async () => ({}),
    eastMoney: async (market, symbols, closeDay) => {
      assert.equal(market, 'CFFEX');
      assert.equal(closeDay, tradingDay);
      assert.ok(symbols.includes('IM2701'));
      return {
        quotes: Object.fromEntries(symbols.map((code) => [
          code, quote(6091, 6150, close, '东方财富收盘快照')
        ]))
      };
    }
  });

  const view = await engine.refresh(['IM'], now);
  const group = view.groups.find((item) => item.code === 'IM');
  assert.equal(group.price, 6130.16);
  const item = contract(view, 'IM', 'IM2701');
  assert.equal(item.price, 6091);
  assert.equal(item.stale, false);
  assert.ok(Math.abs(item.basis - 39.16) < 1e-9);
  assert.ok(item.annual > 0);
});

test('DCE night rows pair 1/5/9 contracts and use holding deadlines for annualization', async () => {
  const night = '2026-12-09';
  const now = localTime(night, '21:15:00');
  const engine = makeEngine({
    sina: async (symbols) => {
      const prices = { I2701: 672, I2705: 650, I2709: 645 };
      return Object.fromEntries(symbols.filter((code) => prices[code]).map((code) => [
        code, quote(prices[code], prices[code] - 2, now, '新浪')
      ]));
    },
    eastMoney: async () => ({
      quotes: {}, listed: ['I2701', 'I2705', 'I2709'], complete: false
    })
  });

  const view = await engine.refresh(['I'], now);
  const group = view.groups.find((item) => item.code === 'I');
  assert.deepEqual(group.rows.map((item) => item.code), ['I2705', 'I2709']);
  const item = contract(view, 'I', 'I2705');
  assert.equal(item.referencePrice, 672);
  assert.equal(item.basis, 22);
  assert.equal(item.expiry, '2027-04-30');
  assert.equal(item.days, 120);
  assert.ok(Math.abs(item.annual - 22 / 672 * 36500 / 120) < 1e-9);
});

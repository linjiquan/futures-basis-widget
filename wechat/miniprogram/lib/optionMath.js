// 期权定价（与 macos/Sources/OptionModels.swift 一致）：无风险利率取 0，
// 只依赖标的价格、行权价、剩余天数与方向。

const SHANGHAI_OFFSET_MS = 8 * 3600 * 1000;
const DAY_MS = 24 * 3600 * 1000;

// Abramowitz & Stegun 7.1.26，误差约 1e-7，足够 IV/Delta 显示精度
function erf(x) {
  const sign = x < 0 ? -1 : 1;
  const ax = Math.abs(x);
  const t = 1 / (1 + 0.3275911 * ax);
  const y = 1 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t
    - 0.284496736) * t + 0.254829592) * t * Math.exp(-ax * ax);
  return sign * y;
}

function normCDF(x) {
  return 0.5 * (1 + erf(x / Math.SQRT2));
}

// 上海时区当天零点，用「平移后的时间戳」表示，避免依赖运行环境时区
function shanghaiStartOfDay(ms) {
  return Math.floor((ms + SHANGHAI_OFFSET_MS) / DAY_MS) * DAY_MS;
}

// 到期日规则：到期月的第四个星期三，返回上海墙钟日期的 UTC 表示
function fourthWednesday(year, month) {
  const first = new Date(Date.UTC(year, month - 1, 1));
  const offset = (3 - first.getUTCDay() + 7) % 7;
  return new Date(Date.UTC(year, month - 1, 1 + offset + 21));
}

// 中金所股指期权到期日规则：到期月的第三个星期五
function thirdFriday(year, month) {
  const first = new Date(Date.UTC(year, month - 1, 1));
  const offset = (5 - first.getUTCDay() + 7) % 7;
  return new Date(Date.UTC(year, month - 1, 1 + offset + 14));
}

function expiryForMonth(month, nowMs = Date.now()) {
  const today = shanghaiStartOfDay(nowMs);
  const year = new Date(today).getUTCFullYear();
  const candidate = fourthWednesday(year, month);
  return candidate.getTime() >= today ? candidate : fourthWednesday(year + 1, month);
}

function daysLeft(expiryMs, nowMs = Date.now()) {
  const days = Math.round((shanghaiStartOfDay(expiryMs) - shanghaiStartOfDay(nowMs)) / DAY_MS);
  return Math.max(0, days);
}

function price(spot, strike, years, sigma, call) {
  if (!(years > 0) || !(sigma > 0) || !(spot > 0) || !(strike > 0)) {
    return Math.max(0, call ? spot - strike : strike - spot);
  }
  const root = sigma * Math.sqrt(years);
  const d1 = (Math.log(spot / strike) + 0.5 * sigma * sigma * years) / root;
  const d2 = d1 - root;
  return call
    ? spot * normCDF(d1) - strike * normCDF(d2)
    : strike * normCDF(-d2) - spot * normCDF(-d1);
}

function impliedVol(premium, spot, strike, days, call) {
  const years = days / 365;
  if (!(premium > 0) || !(years > 0)) return null;
  let low = 0.005;
  let high = 3;
  if (!(price(spot, strike, years, high, call) > premium)) return null;
  for (let i = 0; i < 48; i++) {
    const mid = (low + high) / 2;
    if (price(spot, strike, years, mid, call) > premium) high = mid;
    else low = mid;
  }
  return (low + high) / 2;
}

function delta(spot, strike, days, sigma, call) {
  const years = days / 365;
  if (!(years > 0) || !(sigma > 0) || !(spot > 0) || !(strike > 0)) return null;
  const root = sigma * Math.sqrt(years);
  const d1 = (Math.log(spot / strike) + 0.5 * sigma * sigma * years) / root;
  return call ? normCDF(d1) : normCDF(d1) - 1;
}

function intrinsic(spot, strike, call) {
  return Math.max(0, call ? spot - strike : strike - spot);
}

module.exports = {
  normCDF,
  shanghaiStartOfDay,
  fourthWednesday,
  thirdFriday,
  expiryForMonth,
  daysLeft,
  price,
  impliedVol,
  delta,
  intrinsic
};

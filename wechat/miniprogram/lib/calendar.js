const DAY_MS = 86400000
const SHANGHAI_OFFSET_MS = 8 * 3600000
const HOLIDAY_KEY = 'basis.holidays.v1'

const BUILTIN = {
  2025: [
    '01-01', '01-28', '01-29', '01-30', '01-31', '02-03', '02-04',
    '04-04', '05-01', '05-02', '05-05', '06-02', '10-01', '10-02',
    '10-03', '10-06', '10-07', '10-08'
  ],
  2026: [
    '01-01', '01-02', '02-16', '02-17', '02-18', '02-19', '02-20',
    '02-23', '04-06', '05-01', '05-04', '05-05', '06-19', '09-25',
    '10-01', '10-02', '10-05', '10-06', '10-07'
  ],
  2027: [
    '01-01', '01-02', '01-03', '02-05', '02-06', '02-07', '02-08',
    '02-09', '02-10', '02-11', '02-12', '02-13', '04-03', '04-04',
    '04-05', '05-01', '05-02', '05-03', '05-04', '05-05', '06-09',
    '09-15', '10-01', '10-02', '10-03', '10-04', '10-05', '10-06', '10-07'
  ]
}

function shanghaiDay(stamp) {
  return new Date(stamp + SHANGHAI_OFFSET_MS).toISOString().slice(0, 10)
}

function at(day, hour = 0, minute = 0, second = 0) {
  return Date.parse(day + 'T00:00:00+08:00') + ((hour * 60 + minute) * 60 + second) * 1000
}

function isoDay(year, month, date) {
  return `${year}-${String(month).padStart(2, '0')}-${String(date).padStart(2, '0')}`
}

function addDays(day, days) {
  return shanghaiDay(at(day) + days * DAY_MS)
}

function dayDistance(from, to) {
  return (at(to) - at(from)) / DAY_MS
}

function weekday(day) {
  return new Date(at(day) + SHANGHAI_OFFSET_MS).getUTCDay()
}

function isIsoDay(day) {
  if (typeof day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return false
  const stamp = at(day)
  return Number.isFinite(stamp) && shanghaiDay(stamp) === day
}

function validHolidays(dates, year) {
  if (!Array.isArray(dates) || year < 2025 || year > 2100) return null
  const unique = Array.from(new Set(dates.filter(day => isIsoDay(day) && (
    day.startsWith(`${year}-`) || (day.startsWith(`${year - 1}-12-`) && Number(day.slice(-2)) >= 29)
  )))).sort()
  return unique.filter(day => day.startsWith(`${year}-`)).length >= 10 ? unique : null
}

function createCalendar(storage) {
  let saved
  try { saved = storage.get(HOLIDAY_KEY) } catch (_) { saved = null }
  const extra = {}
  const checked = Object.assign({}, saved && saved.checked)
  const covered = new Set(Object.keys(BUILTIN).map(Number))
  const holidays = new Set()
  Object.keys(BUILTIN).forEach(year => BUILTIN[year].forEach(day => holidays.add(`${year}-${day}`)))

  function addCoverage(year, dates) {
    if (covered.has(year)) return
    const valid = validHolidays(dates, year)
    if (!valid) return
    extra[year] = valid
    covered.add(year)
    valid.forEach(day => holidays.add(day))
  }

  const cachedYears = saved && saved.years || {}
  Object.keys(cachedYears).forEach(year => addCoverage(Number(year), cachedYears[year]))

  function isTradingDay(day) {
    const dow = weekday(day)
    return dow > 0 && dow < 6 && !holidays.has(day)
  }

  function adjacentTradingDay(day, step) {
    const direction = step < 0 ? -1 : 1
    let candidate = addDays(day, direction)
    while (!isTradingDay(candidate)) candidate = addDays(candidate, direction)
    return candidate
  }

  function nightEnabled(day) {
    if (!isTradingDay(day)) return false
    return isTradingDay(addDays(day, weekday(day) === 5 ? 3 : 1))
  }

  function indexDeliveryDate(year, month) {
    const first = isoDay(year, month, 1)
    const friday = addDays(first, (5 - weekday(first) + 7) % 7 + 14)
    let day = friday
    while (covered.has(Number(day.slice(0, 4)))) {
      if (isTradingDay(day)) return { day, estimated: false }
      day = addDays(day, 1)
    }
    return { day: friday, estimated: true }
  }

  function personalHoldingDeadline(code) {
    const year = Number(code.slice(-4, -2)) + 2000
    const month = Number(code.slice(-2))
    const first = isoDay(year, month, 1)
    const endOfMonth = addDays(first, -1)
    const day = adjacentTradingDay(first, -1)
    return {
      day,
      estimated: !covered.has(Number(day.slice(0, 4))) || !covered.has(Number(endOfMonth.slice(0, 4)))
    }
  }

  async function sync(now, fetchHolidays, force) {
    if (typeof fetchHolidays !== 'function') return
    const today = shanghaiDay(now)
    const year = Number(today.slice(0, 4))
    const month = Number(today.slice(5, 7))
    const targets = [year]
    if (month === 1 && year > 2025) targets.unshift(year - 1)
    if (month >= 11) targets.push(year + 1)
    const pending = targets.filter(target => {
      const age = now - checked[target]
      return !covered.has(target) && (force || !Number.isFinite(age) || age < 0 || age >= (target > year ? 7 : 1) * DAY_MS)
    })
    if (!pending.length) return
    await Promise.all(pending.map(async target => {
      checked[target] = now
      try { addCoverage(target, await fetchHolidays(target)) } catch (_) { /* retry after the normal interval */ }
    }))
    try { storage.set(HOLIDAY_KEY, { years: extra, checked }) } catch (_) { /* keep this session in memory */ }
  }

  return { isTradingDay, adjacentTradingDay, nightEnabled, indexDeliveryDate, personalHoldingDeadline, sync }
}

function expectedIndexContracts(product, day, calendar) {
  const contracts = []
  let ordinal = Number(day.slice(0, 4)) * 12 + Number(day.slice(5, 7)) - 1
  while (contracts.length < 4) {
    const year = Math.floor(ordinal / 12)
    const month = ordinal % 12 + 1
    ordinal += 1
    if (contracts.length >= 2 && month % 3 !== 0) continue
    const delivery = calendar.indexDeliveryDate(year, month)
    if (delivery.day >= day) contracts.push({
      code: product + isoDay(year, month, 1).slice(2, 7).replace('-', ''),
      expiry: delivery.day,
      estimated: delivery.estimated
    })
  }
  return contracts
}

function dceContracts(product, day) {
  const contracts = []
  const year = Number(day.slice(0, 4))
  for (let y = year; contracts.length < 3; y += 1) {
    for (const month of [1, 5, 9]) {
      const first = isoDay(y, month, 1)
      if (first > day) contracts.push(product + first.slice(2, 7).replace('-', ''))
      if (contracts.length === 3) break
    }
  }
  return contracts
}

function indexSession(now, calendar) {
  const today = shanghaiDay(now)
  if (calendar.isTradingDay(today)) {
    const open = at(today, 9, 30)
    const lunch = at(today, 11, 30)
    const resume = at(today, 13)
    const close = at(today, 15)
    if (now >= open && now < lunch) return { mode: '盘中', day: today, start: open, end: lunch, ready: open, next: lunch }
    if (now >= lunch && now < resume) return { mode: '午休', day: today, start: open, end: lunch, ready: lunch + 18000, next: resume }
    if (now >= resume && now < close) return { mode: '盘中', day: today, start: resume, end: close, ready: resume, next: close }
  }
  const beforeOpen = calendar.isTradingDay(today) && now < at(today, 9, 30)
  const afterClose = calendar.isTradingDay(today) && now >= at(today, 15)
  const day = afterClose ? today : calendar.adjacentTradingDay(today, -1)
  const nextDay = beforeOpen ? today : calendar.adjacentTradingDay(today, 1)
  return {
    mode: '收盘', day, start: at(day, 13), end: at(day, 15), ready: at(day, 15, 2), next: at(nextDay, 9, 30)
  }
}

const DCE_SESSIONS = [
  { from: [9, 0], to: [10, 15], after: '盘中休市' },
  { from: [10, 30], to: [11, 30], after: '午间休市' },
  { from: [13, 30], to: [15, 0], after: '日盘收盘' }
]

function dceWindow(day, period) {
  return { sessionDay: day, start: at(day, ...period.from), end: at(day, ...period.to) }
}

function dceSession(now, calendar) {
  const today = shanghaiDay(now)
  const previous = calendar.adjacentTradingDay(today, -1)
  const following = calendar.adjacentTradingDay(today, 1)
  const trading = calendar.isTradingDay(today)
  const nextOpen = at(trading && now < at(today, 9) ? today : following, 9)
  const dailyClose = (day, contractDay, mode, next) => {
    const window = dceWindow(day, DCE_SESSIONS[2])
    return Object.assign(window, { mode, day, contractDay, next, ready: window.end + 120000, final: true, active: false })
  }
  const night = (sessionDay, day, active) => {
    const start = at(sessionDay, 21)
    const end = at(sessionDay, 23)
    return {
      mode: active ? '夜盘' : '夜盘休市', day, contractDay: day, sessionDay, start, end,
      next: active ? end : at(day, 9), ready: active ? start : end + 15000, final: false, active
    }
  }

  if (!trading || now < at(today, 9)) {
    const nextDay = trading ? today : following
    return calendar.nightEnabled(previous)
      ? night(previous, nextDay, false)
      : dailyClose(previous, nextDay, trading ? '收盘' : '休市', nextOpen)
  }
  for (let i = 0; i < DCE_SESSIONS.length; i += 1) {
    const period = DCE_SESSIONS[i]
    const window = dceWindow(today, period)
    if (now >= window.start && now < window.end) {
      return Object.assign(window, { mode: '日盘', day: today, contractDay: today, next: window.end, ready: window.start, final: false, active: true })
    }
    if (i < DCE_SESSIONS.length - 1) {
      const next = at(today, ...DCE_SESSIONS[i + 1].from)
      if (now >= window.end && now < next) return Object.assign(window, {
        mode: period.after, day: today, contractDay: today, next, ready: window.end + 15000, final: false, active: false
      })
    }
  }
  if (!calendar.nightEnabled(today)) return dailyClose(today, following, '日盘收盘', nextOpen)
  if (now < at(today, 21)) return dailyClose(today, following, '日盘收盘', at(today, 21))
  return night(today, following, now < at(today, 23))
}

module.exports = {
  DAY_MS, at, shanghaiDay, addDays, dayDistance, isIsoDay, createCalendar,
  expectedIndexContracts, dceContracts, indexSession, dceSession
}

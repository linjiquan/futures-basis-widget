const {
  DAY_MS, at, shanghaiDay, dayDistance, isIsoDay, createCalendar,
  expectedIndexContracts, dceContracts, indexSession, dceSession
} = require('./calendar')

const CACHE_KEY = 'basis.market.v1'
const PRODUCTS = {
  IH: { name: '上证50', spot: 'sh000016' },
  IF: { name: '沪深300', spot: 'sh000300' },
  IC: { name: '中证500', spot: 'sh000905' },
  IM: { name: '中证1000', spot: 'sh000852' },
  I: { name: '铁矿石', listedCount: 12 },
  M: { name: '豆粕', listedCount: 8 }
}
const INDEX_CONTRACT = /^(IH|IF|IC|IM)\d{2}(0[1-9]|1[0-2])$/
const MAX_AGE = 180000

function readObject(storage, key) {
  try {
    const value = storage.get(key)
    return value && typeof value === 'object' && !Array.isArray(value) ? value : {}
  } catch (_) { return {} }
}

function selectedProducts(selected) {
  return Object.keys(PRODUCTS).filter(code => Array.isArray(selected) && selected.includes(code))
}

function usable(quote) {
  return quote && Number.isFinite(quote.price) && quote.price > 0 && Number.isFinite(quote.stamp)
}

function hasPrevious(quote) {
  return quote && Number.isFinite(quote.previous) && quote.previous > 0
}

function values(quote) {
  const previous = hasPrevious(quote) ? quote.previous : null
  const change = previous === null ? null : quote.price - previous
  return {
    price: quote ? quote.price : null, previous, change,
    changePct: change === null ? null : change / previous * 100,
    stamp: quote ? quote.stamp : null, source: quote ? quote.source : null
  }
}

function record(quote, session, reference = null) {
  return { quote, reference, day: session.day, mode: session.mode, start: session.start }
}

function isCloseMode(mode) {
  return mode === '收盘' || mode === '日盘收盘' || mode === '休市'
}

function remember(store, key, incoming) {
  const previous = store[key]
  if (previous) {
    const sameDay = incoming.day === previous.day
    const closeUpgrade = sameDay && isCloseMode(incoming.mode) && !isCloseMode(previous.mode)
    if (!closeUpgrade) {
      if (incoming.quote.stamp < previous.quote.stamp) return false
      if (sameDay && isCloseMode(previous.mode) && incoming.start < previous.start) return false
      if (incoming.reference && previous.reference && incoming.reference.stamp < previous.reference.stamp) return false
    }
    if (incoming.quote.stamp === previous.quote.stamp && hasPrevious(previous.quote) && !hasPrevious(incoming.quote)) {
      incoming.quote = { ...incoming.quote, previous: previous.quote.previous }
    }
  }
  store[key] = incoming
  return true
}

function indexFresh(quote, session, now, future = false) {
  if (!usable(quote) || shanghaiDay(quote.stamp) !== session.day) return false
  const lunch = session.mode === '午休'
  if (lunch && !future && quote.stamp < session.end) return false
  if (!lunch && quote.stamp > session.end) return false
  const age = (lunch ? session.end : now) - quote.stamp
  return quote.stamp >= session.start && quote.stamp <= now + 5000 && age >= (lunch && future ? -59000 : -5000) && age <= MAX_AGE
}

function dceFresh(quote, session, now) {
  if (!usable(quote)) return false
  const age = (session.active ? now : session.end) - quote.stamp
  return quote.stamp >= session.start && quote.stamp <= session.end && age >= -5000 && age <= MAX_AGE
}

// 收盘快照的判定：数据源在收盘后仍会推送更新，时间戳未必定格在 15:00:00
// （实测腾讯指数在 2026-12-23 给的是 16:14:09），所以只要「同一天且不早于收盘」
// 就视为当日收盘数据，否则收盘确认永远不通过，页面会卡在更早的快照上。
function isCloseSnapshot(quote, session) {
  return usable(quote) && shanghaiDay(quote.stamp) === session.day && quote.stamp >= session.end
}

function closeIndexRecord(item, session, paired) {
  return item && item.day === session.day && item.mode === '收盘' && isCloseSnapshot(item.quote, session) && (
    !paired || (item.reference && isCloseSnapshot(item.reference, session) && hasPrevious(item.quote))
  )
}

function dceCloseQuote(quote, session) {
  return usable(quote) && quote.stamp === session.end
}

function pairDce(codes, primary, backup) {
  const base = codes[0]
  const candidates = [primary[base], backup[base]].filter(Boolean)
  let selected = { base: null, pairs: {} }
  for (const near of candidates) {
    const pairs = {}
    for (const code of codes.slice(1)) {
      const far = [primary[code], backup[code]].find(q => q && Math.abs(q.stamp - near.stamp) <= 30000)
      if (far) pairs[code] = far
    }
    if (!selected.base || Object.keys(pairs).length > Object.keys(selected.pairs).length) selected = { base: near, pairs }
  }
  return selected
}

function createEngine(sources, storage) {
  const calendar = createCalendar(storage)
  const cached = readObject(storage, CACHE_KEY)
  const index = { listings: cached.listings || {}, spots: cached.spots || {}, pairs: cached.indexPairs || {} }
  const dce = {
    quotes: cached.dceQuotes || {}, pairs: cached.dcePairs || {},
    listed: new Set(cached.dceListed || []), listings: cached.dceListings || {}
  }
  const live = new Set()
  const attempts = new Map()
  let inFlight

  async function fetch(name, ...args) {
    if (typeof sources[name] !== 'function') return null
    try { return (await sources[name](...args)) || null } catch (_) { return null }
  }

  function nextAttempt(key, interval) {
    return (attempts.get(key) || 0) + interval
  }

  function canAttempt(key, now, interval, force) {
    if (!force && now < nextAttempt(key, interval)) return false
    attempts.set(key, now)
    return true
  }

  function indexContracts(product, day) {
    const listing = index.listings.day === day ? index.listings.contracts : {}
    const codes = Object.keys(listing || {}).filter(code => code.startsWith(product)).sort()
    if (codes.length === 4) return codes.map(code => ({ code, expiry: listing[code], estimated: false }))
    return expectedIndexContracts(product, day, calendar).map(item => ({ ...item, estimated: true }))
  }

  async function updateListings(products, session, now, force) {
    const listing = index.listings.day === session.day ? index.listings.contracts || {} : {}
    const done = products.every(product => Object.keys(listing).filter(code => code.startsWith(product)).length === 4)
    if (done || !canAttempt(`listing:${session.day}`, now, 120000, force)) return
    const raw = await fetch('contracts', session.day)
    const contracts = { ...listing }
    for (const [code, expiry] of Object.entries(raw || {})) {
      if (INDEX_CONTRACT.test(code) && isIsoDay(expiry) && expiry >= session.day) contracts[code] = expiry
    }
    index.listings = { day: session.day, contracts }
  }

  async function refreshIndexOpen(products, session, clock) {
    const pairs = products.flatMap(product => indexContracts(product, session.day).map(item => ({ ...item, product })))
    const symbols = products.map(product => PRODUCTS[product].spot)
    const allSymbols = symbols.concat(pairs.map(item => item.code))
    const lunch = session.mode === '午休'
    const [tencent, sina, lunchQuotes] = await Promise.all([
      fetch('tencent', symbols),
      fetch('sina', allSymbols, { market: 'CFFEX', tradeDay: session.day }),
      lunch ? Promise.all(symbols.map(symbol => fetch('indexLunch', symbol, session.day))) : []
    ])
    const checkNow = clock()
    const candidates = {}
    products.forEach((product, i) => {
      const symbol = PRODUCTS[product].spot
      const quotes = [lunchQuotes[i], tencent && tencent[symbol], sina && sina[symbol]]
      candidates[product] = quotes.filter(q => indexFresh(q, session, checkNow))
      const spot = candidates[product][0]
      const key = `index-spot:${product}`
      live.delete(key)
      if (spot && remember(index.spots, product, record(spot, session))) live.add(key)
    })

    function applyPair(item, future, now) {
      if (!indexFresh(future, session, now, true)) return false
      const spot = candidates[item.product].find(q => indexFresh(q, session, now) && Math.abs(q.stamp - future.stamp) <= 60000)
      if (!spot) return false
      const applied = remember(index.pairs, item.code, record(future, session, spot))
      if (applied) live.add(`index-row:${item.code}`)
      return applied
    }

    const missing = pairs.filter(item => {
      live.delete(`index-row:${item.code}`)
      return !applyPair(item, sina && sina[item.code], checkNow) && candidates[item.product].length > 0
    })
    if (!missing.length) return
    const east = await fetch('eastMoney', 'CFFEX', missing.map(item => item.code))
    const backupNow = clock()
    for (const item of missing) applyPair(item, east && east.quotes && east.quotes[item.code], backupNow)
  }

  async function refreshIndexClose(products, session, now) {
    const missingSpots = products.filter(product => !closeIndexRecord(index.spots[product], session, false))
    const missing = products.flatMap(product => indexContracts(product, session.day)
      .filter(item => !closeIndexRecord(index.pairs[item.code], session, true))
      .map(item => ({ ...item, product })))
    if (!missingSpots.length && !missing.length) return
    const previousDay = calendar.adjacentTradingDay(session.day, -1)
    const [sina, spots] = await Promise.all([
      missing.length ? fetch('sina', missing.map(item => item.code), {
        market: 'CFFEX', tradeDay: session.day, closeDay: session.day
      }) : null,
      Promise.all(missingSpots.map(product => fetch('indexClose', PRODUCTS[product].spot, session.day, previousDay, now)))
    ])
    missingSpots.forEach((product, i) => {
      if (usable(spots[i]) && spots[i].stamp === session.end) remember(index.spots, product, record(spots[i], session))
    })

    const sinaCloses = {}
    for (const item of missing) {
      const q = sina && sina[item.code]
      if (usable(q) && q.stamp === session.end) sinaCloses[item.code] = {
        ...q, source: q.source === '新浪' ? '新浪收盘快照' : q.source
      }
    }
    const official = missing.some(item => !hasPrevious(sinaCloses[item.code])) ? await fetch('futuresCloses', session.day) : null
    const quotes = {}
    for (const item of missing) {
      const fromSina = sinaCloses[item.code]
      const exchangeQuote = official && official[item.code]
      const fromExchange = exchangeQuote && exchangeQuote.stamp === session.end ? exchangeQuote : null
      const cachedRow = index.pairs[item.code]
      const incomplete = fromSina || (cachedRow && cachedRow.quote.stamp === session.end && cachedRow.quote)
      let future = fromSina
      if (!hasPrevious(future) && usable(fromExchange)) future = fromExchange
      if (!hasPrevious(future) && incomplete && hasPrevious(fromExchange)) future = { ...incomplete, previous: fromExchange.previous }
      quotes[item.code] = future
    }

    const remaining = missing.filter(item => !hasPrevious(quotes[item.code])).map(item => item.code)
    // 非交易日（周末/节假日）session.day 是上一交易日，此时同样需要备源补齐收盘价
    const east = remaining.length ? await fetch('eastMoney', 'CFFEX', remaining, session.day) : null
    for (const item of missing) {
      if (!closeIndexRecord(index.spots[item.product], session, false)) continue
      let q = quotes[item.code]
      const fallback = east && east.quotes && east.quotes[item.code]
      if (!hasPrevious(q) && usable(fallback) && fallback.stamp === session.end) {
        if (!usable(q)) q = fallback
        else if (hasPrevious(fallback)) q = { ...q, previous: fallback.previous }
      }
      if (usable(q)) remember(index.pairs, item.code, record(q, session, index.spots[item.product].quote))
    }
  }

  function dceListingStatus(product, code, day) {
    const listing = dce.listings[product]
    if (listing && listing.day === day) return listing.codes.includes(code) ? '已挂牌' : '未挂牌'
    return dce.listed.has(code) ? '已挂牌' : '挂牌待确认'
  }

  async function refreshDce(products, session, clock) {
    const plan = products.map(product => {
      let codes = dceContracts(product, session.contractDay)
      if (session.final) {
        const tradeCodes = dceContracts(product, session.day)
        codes = tradeCodes.includes(codes[0]) ? codes.filter(code => tradeCodes.includes(code)) : []
      }
      if (dceListingStatus(product, codes[0], session.day) === '未挂牌') codes = []
      return { product, codes: codes.filter(code => dceListingStatus(product, code, session.day) !== '未挂牌') }
    }).filter(item => item.codes.length)
    const symbols = plan.flatMap(item => item.codes).filter(code => !session.final || !confirmedDce(dce.quotes[code], session))
    if (!symbols.length) return
    const options = { market: 'DCE', tradeDay: session.day, sessionDay: session.sessionDay }
    if (session.final) options.closeDay = session.day
    const sina = await fetch('sina', symbols, options)
    const check = session.final ? q => dceCloseQuote(q, session) : q => dceFresh(q, session, clock())
    const primary = {}
    for (const code of symbols) {
      const q = sina && sina[code]
      if (check(q)) primary[code] = q
    }
    const missingPair = plan.some(({ codes }) => {
      const result = pairDce(codes, primary, {})
      return !result.base || Object.keys(result.pairs).length < codes.length - 1
    })
    const useBackup = session.final ? symbols.some(code => !primary[code]) : missingPair
    const east = useBackup ? await fetch('eastMoney', 'DCE', symbols, options.closeDay) : null
    const backup = {}
    for (const code of east && east.listed || []) dce.listed.add(code)
    for (const code of symbols) {
      const q = east && east.quotes && east.quotes[code]
      if (check(q)) backup[code] = q
    }
    if (east && east.complete && Object.keys(backup).length && Array.isArray(east.listed)) {
      for (const product of products) {
        const codes = Array.from(new Set(east.listed.filter(code => code.startsWith(product))))
        if (codes.length === PRODUCTS[product].listedCount) dce.listings[product] = { day: session.day, codes }
      }
    }

    if (session.final) {
      for (const code of symbols) {
        const q = primary[code] || backup[code]
        if (q) {
          dce.listed.add(code)
          remember(dce.quotes, code, record(q, session))
        }
      }
      for (const { codes } of plan) {
        const near = dce.quotes[codes[0]]
        if (!confirmedDce(near, session)) continue
        for (const code of codes.slice(1)) {
          const far = dce.quotes[code]
          if (confirmedDce(far, session)) remember(dce.pairs, `${codes[0]}/${code}`, record(far.quote, session, near.quote))
        }
      }
      return
    }

    for (const { codes } of plan) {
      const near = codes[0]
      const { base, pairs } = pairDce(codes, primary, backup)
      live.delete(`dce-quote:${near}`)
      if (base && remember(dce.quotes, near, record(base, session))) live.add(`dce-quote:${near}`)
      for (const code of codes.slice(1)) {
        const key = `${near}/${code}`
        live.delete(`dce-row:${key}`)
        if (pairs[code] && remember(dce.pairs, key, record(pairs[code], session, base))) live.add(`dce-row:${key}`)
      }
      for (const code of codes) if (primary[code] || backup[code]) dce.listed.add(code)
    }
  }

  function confirmedDce(item, session) {
    return item && item.day === session.day && isCloseMode(item.mode) && item.quote.stamp === session.end
  }

  function validIndexRecord(item, session, now, key, paired) {
    if (session.mode === '收盘') return closeIndexRecord(item, session, paired)
    if (!item || item.start !== session.start || !indexFresh(item.quote, session, now, paired)) return false
    if (paired && (!indexFresh(item.reference, session, now) || Math.abs(item.quote.stamp - item.reference.stamp) > 60000)) return false
    return session.mode === '午休' || live.has(key)
  }

  function validDceRecord(item, session, now, key) {
    if (!item || item.day !== session.day || item.start !== session.start) return false
    if (session.final) return confirmedDce(item, session) && (!item.reference || item.reference.stamp === session.end)
    return dceFresh(item.quote, session, now) && (!item.reference || dceFresh(item.reference, session, now)) && (
      !session.active || live.has(key)
    )
  }

  function status(quote, fresh, mode, waiting) {
    if (fresh) return mode
    if (waiting) return quote ? '上次有效·待收盘' : '待收盘'
    return quote ? '上次有效' : '暂无报价'
  }

  function commodityStatus(product, code, quote, fresh, session, waiting) {
    if (!quote) {
      const listing = dceListingStatus(product, code, session.day)
      if (listing === '未挂牌' || (!waiting && listing === '挂牌待确认')) return listing
    }
    return status(quote, fresh, session.mode, waiting)
  }

  function buildIndexGroup(product, session, now) {
    const item = index.spots[product]
    const quote = item && item.quote
    const fresh = !!validIndexRecord(item, session, now, `index-spot:${product}`, false)
    const waiting = session.mode === '收盘' && session.day === shanghaiDay(now)
    const rows = indexContracts(product, session.day).map((contract, i) => {
      const pair = index.pairs[contract.code]
      const future = pair && pair.quote
      const reference = pair && pair.reference
      const current = !!validIndexRecord(pair, session, now, `index-row:${contract.code}`, true)
      const days = dayDistance(future ? shanghaiDay(future.stamp) : session.day, contract.expiry)
      const basis = reference && future ? reference.price - future.price : null
      return {
        ...contract, ...values(future), days, basis,
        annual: basis !== null && days > 0 ? basis / reference.price * 36500 / days : null,
        referencePrice: reference ? reference.price : null, referenceSource: reference ? reference.source : null,
        referenceStamp: reference ? reference.stamp : null, referenceCode: PRODUCTS[product].spot,
        stale: !current, status: status(future, current, session.mode, waiting),
        nearDelivery: days > 0 && days <= 3, highlightCode: i === 0, tradeDate: pair ? pair.day : session.day
      }
    })
    return {
      code: product, name: PRODUCTS[product].name, ...values(quote), status: status(quote, fresh, session.mode, waiting),
      warning: !fresh, rows, tradeDate: item ? item.day : session.day
    }
  }

  function buildDceGroup(product, session, now) {
    const [near, ...farCodes] = dceContracts(product, session.contractDay)
    const item = dce.quotes[near]
    const quote = item && item.quote
    const fresh = !!validDceRecord(item, session, now, `dce-quote:${near}`)
    const nearDeadline = calendar.personalHoldingDeadline(near)
    const waiting = session.final && session.day === shanghaiDay(now)
    const rows = farCodes.map(code => {
      const key = `${near}/${code}`
      const pair = dce.pairs[key]
      const far = pair && pair.quote
      const reference = pair && pair.reference
      const current = !!validDceRecord(pair, session, now, `dce-row:${key}`)
      const deadline = calendar.personalHoldingDeadline(code)
      const days = dayDistance(nearDeadline.day, deadline.day)
      const basis = far && reference ? reference.price - far.price : null
      return {
        code, ...values(far), days, basis, annual: basis !== null && days > 0 ? basis / reference.price * 36500 / days : null,
        referencePrice: reference ? reference.price : null, referenceSource: reference ? reference.source : null,
        referenceStamp: reference ? reference.stamp : null, referenceCode: near, referenceExpiry: nearDeadline.day,
        expiry: deadline.day, estimated: nearDeadline.estimated || deadline.estimated, stale: !current,
        status: commodityStatus(product, code, far, current, session, waiting),
        nearDelivery: false, tradeDate: pair ? pair.day : session.day
      }
    })
    return {
      code: product, name: PRODUCTS[product].name, referenceCode: near, referenceExpiry: nearDeadline.day,
      ...values(quote), status: commodityStatus(product, near, quote, fresh, session, waiting), warning: !fresh, rows,
      tradeDate: item ? item.day : session.day
    }
  }

  function retryKey(market, session, products) {
    return `${market}:${session.day}:${session.start}:${session.mode}:${products.join(',')}`
  }

  function groupNeedsData(group) {
    return (group.warning && group.status !== '未挂牌') || group.rows.some(row => row.stale && row.status !== '未挂牌')
  }

  function groupWait(market, session, groups, now) {
    const boundary = session.next - now
    if (session.active || session.mode === '盘中') return Math.min(5000, boundary)
    const pending = groups.some(groupNeedsData)
    if (!pending) return boundary
    if (session.ready > now) return Math.min(boundary, session.ready - now)
    const interval = session.mode === '午休' ? 60000 : 120000
    const key = retryKey(market, session, groups.map(group => group.code))
    return Math.min(boundary, Math.max(500, nextAttempt(key, interval) - now))
  }

  function snapshot(selected, nowMs = Date.now()) {
    const products = selectedProducts(selected)
    const indexTime = indexSession(nowMs, calendar)
    const dceTime = dceSession(nowMs, calendar)
    const indexGroups = []
    const dceGroups = []
    for (const product of products) {
      if (PRODUCTS[product].spot) indexGroups.push(buildIndexGroup(product, indexTime, nowMs))
      else dceGroups.push(buildDceGroup(product, dceTime, nowMs))
    }
    const groups = indexGroups.concat(dceGroups)
    const quotes = groups.flatMap(group => [group.stamp, ...group.rows.flatMap(row => [row.stamp, row.referenceStamp])]).filter(Number.isFinite)
    const modes = new Set()
    const tradeDates = []
    const waits = []
    if (indexGroups.length) {
      modes.add(indexTime.mode)
      tradeDates.push(indexTime.day)
      waits.push(groupWait('CFFEX', indexTime, indexGroups, nowMs))
    }
    if (dceGroups.length) {
      modes.add(dceTime.mode)
      tradeDates.push(dceTime.day)
      waits.push(groupWait('DCE', dceTime, dceGroups, nowMs))
    }
    return {
      groups, nextRefreshMs: waits.length ? Math.max(500, Math.min(...waits)) : 60000,
      mode: Array.from(modes).join(' / ') || '休市', hasError: groups.some(groupNeedsData),
      isLive: Boolean((indexGroups.length && indexTime.mode === '盘中') || (dceGroups.length && dceTime.active)),
      asOf: quotes.length ? Math.max(...quotes) : null, tradeDate: tradeDates.sort().pop() || shanghaiDay(nowMs)
    }
  }

  function save(now) {
    const cutoff = now - 32 * DAY_MS
    for (const quotes of [index.pairs, dce.quotes, dce.pairs]) {
      for (const [key, val] of Object.entries(quotes)) if (val && val.quote && val.quote.stamp < cutoff) delete quotes[key]
    }
    for (const [key, when] of attempts) if (when < cutoff) attempts.delete(key)
    const currentMonth = shanghaiDay(now).slice(2, 7).replace('-', '')
    dce.listed = new Set(Array.from(dce.listed).filter(code => code.slice(-4) >= currentMonth))
    try {
      storage.set(CACHE_KEY, {
        listings: index.listings, spots: index.spots, indexPairs: index.pairs,
        dceQuotes: dce.quotes, dcePairs: dce.pairs, dceListed: Array.from(dce.listed), dceListings: dce.listings
      })
    } catch (_) { /* keep the last usable snapshot in memory */ }
  }

  async function update(products, now, force) {
    if (!products.length) return snapshot(products, now)
    const started = Date.now()
    const clock = () => now + Math.max(0, Date.now() - started)
    await calendar.sync(now, year => fetch('holidays', year), force)
    const indices = products.filter(code => PRODUCTS[code].spot)
    const commodities = products.filter(code => !PRODUCTS[code].spot)
    const indexTime = indexSession(clock(), calendar)
    const dceTime = dceSession(clock(), calendar)
    const indexJob = async () => {
      if (!indices.length) return
      await updateListings(indices, indexTime, clock(), force)
      const mode = indexTime.mode
      if (clock() < indexTime.ready) return
      if (mode === '午休' && !force && !indices.some(code => groupNeedsData(buildIndexGroup(code, indexTime, clock())))) return
      const interval = mode === '盘中' ? 4500 : mode === '午休' ? 60000 : 120000
      if (!canAttempt(retryKey('CFFEX', indexTime, indices), clock(), interval, force)) return
      if (mode === '收盘') await refreshIndexClose(indices, indexTime, clock())
      else await refreshIndexOpen(indices, indexTime, clock)
    }
    const dceJob = async () => {
      if (!commodities.length || clock() < dceTime.ready) return
      const interval = dceTime.active ? 4500 : 120000
      if (canAttempt(retryKey('DCE', dceTime, commodities), clock(), interval, force)) await refreshDce(commodities, dceTime, clock)
    }
    await Promise.all([indexJob(), dceJob()])
    save(clock())
    return snapshot(products, clock())
  }

  function refresh(selected, nowMs = Date.now(), force = false) {
    const products = selectedProducts(selected)
    const key = products.join(',')
    if (inFlight && inFlight.key === key && !force) return inFlight.promise
    const before = inFlight ? inFlight.promise.catch(() => {}) : Promise.resolve()
    const promise = before.then(() => update(products, nowMs, force)).finally(() => {
      if (inFlight && inFlight.promise === promise) inFlight = null
    })
    inFlight = { key, promise }
    return promise
  }

  return { snapshot, refresh }
}

module.exports = { createEngine }

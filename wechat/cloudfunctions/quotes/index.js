'use strict';

const http = require('node:http');
const https = require('node:https');
const { TextDecoder } = require('node:util');

const SINA_SYMBOL = /^(?:sh000016|sh000300|sh000905|sh000852|nf_(?:IH|IF|IC|IM|I|M)\d{2}(?:0[1-9]|1[0-2]))$/;
const INDEX_FUTURE = '(?:IH|IF|IC|IM)\\d{2}(?:0[1-9]|1[0-2])';
const INDEX_XML = new RegExp('<INSTRUMENT_ID>\\s*' + INDEX_FUTURE + '\\s*</INSTRUMENT_ID>');
const INDEX_CSV = new RegExp('^\\s*"?' + INDEX_FUTURE + '"?\\s*$');
const MAX_BYTES = 2 * 1024 * 1024;
const TIMEOUT_MS = 4500;

function exchangeRoute(action, day) {
  if (typeof day !== 'string' || !/^20\d{2}-\d{2}-\d{2}$/.test(day)) return null;
  const date = new Date(day + 'T00:00:00Z');
  if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== day) return null;
  const compact = day.replace(/-/g, '');
  const folder = compact.slice(0, 6) + '/' + compact.slice(6);
  const base = 'http://www.cffex.com.cn/sj/';
  return action === 'contracts'
    ? base + 'jycs/' + folder + '/index.xml'
    : base + 'hqsj/rtj/' + folder + '/' + compact + '_1.csv';
}

function route(event) {
  if (event.action === 'sina') {
    if (!Array.isArray(event.names) || !event.names.length || event.names.length > 24
        || event.names.some((name) => typeof name !== 'string' || !SINA_SYMBOL.test(name))) return null;
    return {
      url: 'https://hq.sinajs.cn/list=' + [...new Set(event.names)].join(','),
      referer: 'https://finance.sina.com.cn/',
    };
  }
  if (event.action === 'contracts' || event.action === 'futuresCloses') {
    const url = exchangeRoute(event.action, event.day);
    return url ? { url } : null;
  }
  return null;
}

function fetchQuoteText({ url, referer }) {
  return new Promise((resolve, reject) => {
    const transport = url.startsWith('https:') ? https : http;
    const headers = { 'User-Agent': 'Mozilla/5.0', 'Accept-Encoding': 'identity' };
    if (referer) headers.Referer = referer;
    const request = transport.get(url, { headers }, (response) => {
      if (response.statusCode !== 200) {
        response.resume();
        reject(new Error('Upstream HTTP ' + response.statusCode));
        return;
      }
      let size = 0;
      const chunks = [];
      response.on('data', (chunk) => {
        size += chunk.length;
        if (size > MAX_BYTES) {
          request.destroy(new Error('Upstream response too large'));
          return;
        }
        chunks.push(chunk);
      });
      response.on('error', reject);
      response.on('end', () => {
        try {
          resolve(new TextDecoder('gb18030').decode(Buffer.concat(chunks)));
        } catch (error) {
          reject(error);
        }
      });
    });
    const timer = setTimeout(() => request.destroy(new Error('Upstream timeout')), TIMEOUT_MS);
    request.on('error', reject);
    request.on('close', () => clearTimeout(timer));
  });
}

function reduceExchangeResponse(action, text) {
  // The exchange publishes every contract in these files. Keep this relay's
  // response small by returning only index futures; preserve the CSV header.
  if (action === 'contracts') {
    if (text.includes('\0') || /<!DOCTYPE/i.test(text)) return '';
    const rows = text.match(/<INDEX>[\s\S]*?<\/INDEX>/g) || [];
    return rows.filter((row) => INDEX_XML.test(row)).join('\n');
  }
  if (action === 'futuresCloses') {
    const [header, ...rows] = text.split(/\r?\n/);
    const codeColumn = header.split(',').findIndex((cell) => cell.trim().replace(/"/g, '') === '合约代码');
    if (codeColumn < 0) return '';
    return [header, ...rows.filter((row) => INDEX_CSV.test(row.split(',')[codeColumn] || ''))].join('\n');
  }
  return text;
}

exports.main = async function main(event = {}) {
  const upstream = route(event || {});
  if (!upstream) return { ok: false, error: 'unsupported request' };
  try {
    const text = await fetchQuoteText(upstream);
    return { ok: true, text: reduceExchangeResponse(event.action, text) };
  } catch (_) {
    return { ok: false, error: 'upstream unavailable' };
  }
};

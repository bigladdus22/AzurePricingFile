// Proxy for the Azure Retail Prices API (https://prices.azure.com/api/retail/prices).
// The browser calls /api/prices; this function pages through the results server-side,
// trims each record to the fields the front end uses, and caches the answer for 6 hours.
const { app } = require('@azure/functions');

const API = 'https://prices.azure.com/api/retail/prices';
const CURRENCIES = new Set(['USD', 'GBP', 'EUR', 'AUD', 'CAD', 'CHF', 'DKK', 'NOK', 'SEK', 'NZD', 'JPY', 'INR', 'BRL', 'KRW', 'TWD']);
const PRICE_TYPES = new Set(['Consumption', 'Reservation', 'DevTestConsumption']);
const SERVICE_OK = /^[A-Za-z0-9 ()\-\/&.,+]{1,80}$/;
const REGION_OK = /^[a-z0-9]{0,40}$/;
const MAX_PAGES = 60;            // 60,000 meters - enough for one service across all regions
const TTL_MS = 6 * 3600 * 1000;
const cache = new Map();         // per warm instance only; may be recycled at any time

const trim = (i) => ({
  serviceName: i.serviceName, armRegionName: i.armRegionName, location: i.location,
  productName: i.productName, skuName: i.skuName, meterName: i.meterName, meterId: i.meterId,
  unitOfMeasure: i.unitOfMeasure, tierMinimumUnits: i.tierMinimumUnits, retailPrice: i.retailPrice,
  reservationTerm: i.reservationTerm, isPrimaryMeterRegion: i.isPrimaryMeterRegion,
  effectiveStartDate: i.effectiveStartDate, type: i.type
});

app.http('prices', {
  methods: ['GET'],
  authLevel: 'anonymous', // Static Web Apps route rules require sign-in before /api is reachable
  handler: async (request, context) => {
    const service = (request.query.get('service') || '').trim();
    const region = (request.query.get('region') || '').trim().toLowerCase();
    const priceType = (request.query.get('priceType') || 'Consumption').trim();
    const currency = (request.query.get('currency') || 'GBP').trim().toUpperCase();

    if (!SERVICE_OK.test(service)) return { status: 400, jsonBody: { error: 'Invalid or missing service name' } };
    if (!REGION_OK.test(region)) return { status: 400, jsonBody: { error: 'Invalid region (use ARM name, e.g. uksouth)' } };
    if (!PRICE_TYPES.has(priceType)) return { status: 400, jsonBody: { error: 'Invalid priceType' } };
    if (!CURRENCIES.has(currency)) return { status: 400, jsonBody: { error: 'Unsupported currency' } };

    const key = [service, region, priceType, currency].join('|');
    const hit = cache.get(key);
    if (hit && Date.now() - hit.at < TTL_MS) return { jsonBody: hit.body };

    const filters = [`serviceName eq '${service.replace(/'/g, "''")}'`, `priceType eq '${priceType}'`];
    // Some meters (Private Link, SQL licences) are listed under armRegionName 'Global'
    if (region) filters.push(`armRegionName eq '${region === 'global' ? 'Global' : region}'`);
    let url = `${API}?currencyCode='${currency}'&$filter=${encodeURIComponent(filters.join(' and '))}`;

    const items = [];
    let pages = 0;
    try {
      while (url && pages < MAX_PAGES) {
        pages++;
        let res, attempt = 0;
        while (true) {
          res = await fetch(url);
          if (res.ok || attempt >= 3 || (res.status < 500 && res.status !== 429)) break;
          attempt++;
          await new Promise((r) => setTimeout(r, 1500 * attempt)); // back off on throttling
        }
        if (!res.ok) return { status: 502, jsonBody: { error: `Retail Prices API returned ${res.status}` } };
        const data = await res.json();
        for (const i of data.Items || []) items.push(trim(i));
        url = data.NextPageLink;
      }
    } catch (e) {
      context.error(e);
      return { status: 502, jsonBody: { error: 'Could not reach the Retail Prices API' } };
    }

    const body = { key, currency, pages, truncated: Boolean(url), retrieved: new Date().toISOString(), count: items.length, items };
    cache.set(key, { at: Date.now(), body });
    context.log(`${key}: ${items.length} meters in ${pages} page(s)`);
    return { jsonBody: body };
  }
});

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = (path: string) => readFileSync(new URL(path, import.meta.url), 'utf8');

const api = read('../src/lib/api.ts');
const app = read('../src/App.tsx');
const migration = read('../supabase/migrations/019_inventory_and_sales_consistency.sql');

function functionBody(name: string): string {
  const start = migration.indexOf(`FUNCTION public.${name}`);
  assert.notEqual(start, -1, `${name} is missing from migration 019`);
  const end = migration.indexOf('$$;', start);
  assert.notEqual(end, -1, `${name} has no body terminator`);
  return migration.slice(start, end);
}

function sliceBetween(source: string, startMarker: string, endMarker: string): string {
  const start = source.indexOf(startMarker);
  assert.notEqual(start, -1, `missing marker: ${startMarker}`);
  const end = source.indexOf(endMarker, start + startMarker.length);
  assert.notEqual(end, -1, `missing end marker: ${endMarker}`);
  return source.slice(start, end);
}

test('inventory list hides archived products and surfaces read errors', () => {
  const body = sliceBetween(api, 'export async function listInventory', 'export async function listSales');
  assert.match(body, /\.is\('deleted_at', null\)/, 'archived products must be filtered out');
  assert.match(body, /if \(error\) throw new Error\(error\.message\)/, 'read failures must not look like an empty inventory');
});

test('dashboard and reports only count closed orders that still have a sale', () => {
  const dashboard = sliceBetween(api, 'export async function getDashboard', 'export async function getReports');
  const reports = sliceBetween(api, 'export async function getReports', 'export async function getOwnerProfit');
  assert.match(dashboard, /sales!inner\(id\)/, 'dashboard profit must ignore orphan closed orders');
  assert.match(reports, /sales!inner\(id\)/, 'report profit must ignore orphan closed orders');
  assert.match(dashboard, /select\('stock, low_stock_limit'\)\.is\('deleted_at', null\)/, 'low-stock count must ignore archived products');
});

test('inventory page is editable and persists through updateProduct', () => {
  const body = sliceBetween(app, 'function InventoryPage()', 'function SalesPage()');
  assert.match(body, /apiUpdateProduct\(row\.productId/, 'inventory edits must persist through updateProduct');
  assert.match(body, /input-inventory-price-/, 'selling price must be editable from inventory');
  assert.match(body, /input-inventory-stock-/, 'stock must be editable from inventory');
  assert.match(body, /input-inventory-limit-/, 'low-stock limit must be editable from inventory');
  assert.match(body, /button-save-inventory-/, 'each row needs an explicit save action');
  assert.match(body, /تعذّر الحفظ/, 'save failures must be visible to the user');
});

test('order sync retries transient failures without reverting local quantities', () => {
  const body = sliceBetween(app, 'const safeSyncNow = async () => {', 'const scheduleSync');
  assert.match(body, /for \(let attempt = 0; attempt < 3; attempt/, 'sync must retry before giving up');
  assert.match(body, /toast\(\{[\s\S]*تعذّر حفظ التعديل/, 'persistent sync failure must be shown');
  assert.ok(!/loadOrder\(\)/.test(body), 'a failed sync must not reload and silently undo the edit');
});

test('profit Excel export keeps invoice numbers and skips orphan orders', () => {
  const body = sliceBetween(api, 'export async function exportProfitRows', 'export async function listUsers');
  assert.match(body, /select\('id, closed_at, order_items\([\s\S]*sales!inner\(id\)'\)/, 'export must select the order id and require a live sale');
  assert.match(body, /invoiceByOrder\.get\(order\.id\)/, 'invoice numbers must resolve from the real sale');
});

test('migration 019 cleans orphan orders when invoices are deleted', () => {
  for (const name of ['delete_sale', 'admin_delete_sales']) {
    const body = functionBody(name);
    assert.match(body, /IF NOT public\.is_admin\(\)/, `${name} stays admin-only`);
    assert.match(body, /DELETE FROM public\.orders/, `${name} must remove the closed order`);
    assert.match(body, /NOT EXISTS \(SELECT 1 FROM public\.sales/, `${name} must not delete shared orders`);
  }
});

test('migration 019 stops orphan orders from inflating money figures', () => {
  assert.match(
    functionBody('get_owner_profit'),
    /EXISTS \(SELECT 1 FROM public\.sales s WHERE s\.order_id = o\.id\)/,
    'owner profit must require a live sale',
  );
  const closeable = functionBody('list_closeable_months');
  assert.match(closeable, /JOIN sales s ON s\.order_id = bb\.order_id/, 'monthly profit must require a live sale');
  assert.match(closeable, /IF NOT public\.is_admin\(\)/, 'month listing stays admin-only');

  const top = functionBody('top_sold_products');
  assert.match(top, /p\.deleted_at IS NULL/, 'archived products must stay out of top-sold');
  assert.match(top, /JOIN sales s ON s\.order_id = oi\.order_id/, 'top-sold must count real sales only');
});

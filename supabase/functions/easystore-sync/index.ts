// easystore-sync: EasyStore <-> Supabase products (POS)
//
// 1. Push (POS -> EasyStore): store inventory changes queued in
//    public.easystore_outbox are sent with the EasyStore 4.0
//    inventory_levels/adjust API (relative +/-, primary location).
// 2. Pull (EasyStore -> POS): product fields (name, price, ...) follow
//    EasyStore; online stock changes are applied to POS as deltas through
//    public.apply_easystore_inventory (row-locked, logged), never as an
//    absolute overwrite, so they cannot clobber a concurrent POS checkout.
//
// Requests (POST, JSON body):
//   header x-sync-secret == SYNC_SECRET (manual button in POS):
//     {"dry_run": true}  -> report only, no writes, no push
//     {}                 -> push queued changes, then full pull
//   header x-sync-secret == Vault secret "easystore_cron_secret" (pg_cron):
//     {"mode": "push"}   -> push queued changes only (every minute)
//     {"mode": "full"}   -> push, then full pull (every 30 minutes)
// Only one run at a time (lease in public.easystore_sync_state); a busy
// run answers 409.
//
// Env: EASYSTORE_SHOP, EASYSTORE_ACCESS_TOKEN, SYNC_SECRET,
//      SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (auto-injected)
// Cost price: EasyStore's per-variant cost (成本價) goes to
// products.cost_price for the POS profit report; blank / 0 = unknown (null).
// Dual barcode: products.barcode is always the internal 6-digit code;
// the manufacturer (JAN/EAN/UPC) barcode from EasyStore goes to
// products.factory_barcode and never replaces the internal code.

const SHOP = Deno.env.get("EASYSTORE_SHOP") ?? "";
const TOKEN = Deno.env.get("EASYSTORE_ACCESS_TOKEN") ?? "";
const SYNC_SECRET = Deno.env.get("SYNC_SECRET") ?? "";
const SB_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SB_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
// Only for local tests; production always uses https://{EASYSTORE_SHOP}
const ES_BASE = Deno.env.get("EASYSTORE_BASE_URL") ?? `https://${SHOP}`;

const sbHeaders = {
  "apikey": SB_KEY,
  "Authorization": `Bearer ${SB_KEY}`,
  "Content-Type": "application/json",
};

// CORS for the POS web app manual-sync button (GitHub Pages origin only).
// The x-sync-secret header is still required for the actual POST.
const corsHeaders = {
  "Access-Control-Allow-Origin": "https://cchiouyu.github.io",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "content-type, x-sync-secret",
  "Access-Control-Max-Age": "86400",
};

function jsonResponse(body: any, status = 200): Response {
  return Response.json(body, { status, headers: corsHeaders });
}

async function rpc(fn: string, args: Record<string, any>): Promise<any> {
  const res = await fetch(`${SB_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: sbHeaders,
    body: JSON.stringify(args),
  });
  if (!res.ok) {
    throw new Error(`Supabase rpc ${fn} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

// ---------------------------------------------------------------------------
// Push: POS inventory changes -> EasyStore
// ---------------------------------------------------------------------------
async function fetchPrimaryLocationId(): Promise<number> {
  const res = await fetch(`${ES_BASE}/api/3.0/locations.json`, {
    headers: { "EasyStore-Access-Token": TOKEN },
  });
  if (!res.ok) {
    throw new Error(`EasyStore locations ${res.status}: ${(await res.text()).slice(0, 300)}`);
  }
  const data = await res.json();
  const list: any[] = data.locations ?? data.data ?? [];
  const primary = list.find((l) => l.is_primary === true) ?? (list.length === 1 ? list[0] : null);
  if (!primary?.id) {
    throw new Error(`EasyStore primary location not found (${list.length} locations)`);
  }
  return Number(primary.id);
}

async function pushOutbox(deadlineMs: number) {
  const result = { claimed: 0, sent: 0, retry: 0, failed: 0, errors: [] as string[], location_id: null as number | null };
  let locationId: number | null = null;

  while (Date.now() < deadlineMs) {
    const batch: any[] = await rpc("easystore_claim_outbox", { p_limit: 50 });
    if (!batch?.length) break;
    result.claimed += batch.length;

    if (locationId == null) {
      try {
        locationId = await fetchPrimaryLocationId();
        result.location_id = locationId;
      } catch (e: any) {
        const msg = String(e?.message ?? e);
        result.errors.push(msg);
        for (const item of batch) {
          await rpc("easystore_finish_outbox", { p_id: item.id, p_result: "retry", p_error: msg });
          result.retry++;
        }
        break;
      }
    }

    let stop = false;
    for (const item of batch) {
      if (stop || Date.now() >= deadlineMs) {
        await rpc("easystore_finish_outbox", { p_id: item.id, p_result: "retry", p_error: "deferred" });
        result.retry++;
        continue;
      }
      let outcome = "retry";
      let error: string | null = null;
      try {
        const res = await fetch(`${ES_BASE}/api/4.0/inventory_levels/adjust.json`, {
          method: "PUT",
          headers: { "EasyStore-Access-Token": TOKEN, "Content-Type": "application/json" },
          body: JSON.stringify({
            variant_id: Number(item.variant_id),
            location_id: locationId,
            adjustment_quantity: item.adjustment,
          }),
        });
        if (res.ok) {
          outcome = "ok";
        } else {
          error = `HTTP ${res.status}: ${(await res.text()).slice(0, 300)}`;
          if (res.status === 429) {
            stop = true; // rate limited: try again next minute
          } else if (res.status === 401 || res.status === 403) {
            stop = true; // token / scope problem: keep queued, report
          } else if (res.status >= 400 && res.status < 500) {
            outcome = "failed"; // e.g. variant no longer exists online
          }
        }
      } catch (e: any) {
        error = String(e?.message ?? e);
      }
      await rpc("easystore_finish_outbox", { p_id: item.id, p_result: outcome, p_error: error });
      if (outcome === "ok") result.sent++;
      else if (outcome === "failed") result.failed++;
      else result.retry++;
      if (error && result.errors.length < 10) result.errors.push(`variant ${item.variant_id}: ${error}`);
    }
    if (stop) break;
  }
  return result;
}

// ---------------------------------------------------------------------------
// Pull: EasyStore -> POS
// ---------------------------------------------------------------------------
async function fetchEasyStoreProducts(): Promise<any[]> {
  const all: any[] = [];
  const seen = new Set<number>();
  let page = 1;
  let pageCount = 1;
  while (page <= pageCount) {
    const url = `${ES_BASE}/api/3.0/products.json?limit=50&page=${page}&sort=id.asc`;
    const res = await fetch(url, {
      headers: { "EasyStore-Access-Token": TOKEN },
    });
    if (!res.ok) {
      throw new Error(`EasyStore API ${res.status}: ${(await res.text()).slice(0, 300)}`);
    }
    const data = await res.json();
    pageCount = data.page_count ?? 1;
    for (const p of data.products ?? []) {
      if (!seen.has(p.id)) {
        seen.add(p.id);
        // Deduplicate variants inside the product as well
        if (Array.isArray(p.variants)) {
          const vSeen = new Set<number>();
          p.variants = p.variants.filter((v: any) => {
            if (vSeen.has(v.id)) return false;
            vSeen.add(v.id);
            return true;
          });
        }
        all.push(p);
      }
    }
    page++;
  }
  return all;
}

async function fetchPosProducts(): Promise<any[]> {
  const cols = "id,handle,name,variant_name,option_name,barcode,factory_barcode,price,inventory,sku," +
    "image_url,collection,collections,published,enabled,easystore_product_id," +
    "easystore_variant_id,last_easystore_inventory,cost_price";
  const all: any[] = [];
  const pageSize = 1000;
  for (let from = 0;; from += pageSize) {
    const res = await fetch(
      `${SB_URL}/rest/v1/products?select=${cols}&order=id.asc`,
      {
        headers: {
          ...sbHeaders,
          "Range-Unit": "items",
          "Range": `${from}-${from + pageSize - 1}`,
        },
      },
    );
    if (!res.ok) {
      throw new Error(`Supabase read ${res.status}: ${(await res.text()).slice(0, 300)}`);
    }
    const rows = await res.json();
    all.push(...rows);
    if (rows.length < pageSize) break;
  }
  return all;
}

async function writeBatch(method: string, path: string, rows: any[], extraHeaders = {}) {
  for (let i = 0; i < rows.length; i += 500) {
    const chunk = rows.slice(i, i + 500);
    const res = await fetch(`${SB_URL}/rest/v1/${path}`, {
      method,
      headers: { ...sbHeaders, ...extraHeaders },
      body: JSON.stringify(chunk),
    });
    if (!res.ok) {
      throw new Error(
        `Supabase ${method} ${path} ${res.status}: ${(await res.text()).slice(0, 500)}`,
      );
    }
  }
}

// EasyStore variant cost price (成本價, field "cost_price"). Blank, 0 or
// unreadable = unknown.
function esCost(v: any): number | null {
  const raw = v?.cost_price;
  if (raw == null || raw === "") return null;
  const n = typeof raw === "number" ? raw : parseFloat(String(raw));
  return Number.isFinite(n) && n > 0 ? Math.round(n * 100) / 100 : null;
}

function eq(a: any, b: any): boolean {
  if (Array.isArray(a) || Array.isArray(b)) {
    return JSON.stringify(a ?? []) === JSON.stringify(b ?? []);
  }
  const na = typeof a === "string" && a.trim() !== "" ? Number(a) : a;
  const nb = typeof b === "string" && b.trim() !== "" ? Number(b) : b;
  if (typeof na === "number" && typeof nb === "number" && !Number.isNaN(na) && !Number.isNaN(nb)) {
    return Math.abs(na - nb) < 0.001;
  }
  return (a ?? "") === (b ?? "");
}

async function pull(dryRun: boolean, started: number) {
  const [esProducts, posRows] = await Promise.all([
    fetchEasyStoreProducts(),
    fetchPosProducts(),
  ]);

  // Indexes over existing POS rows
  const byVariantId = new Map<number, any>();
  const byHandleVariant = new Map<string, any[]>();
  const byHandle = new Map<string, any[]>();
  const byNameVariant = new Map<string, any[]>();
  const usedBarcodes = new Set<string>();
  const usedFactoryBarcodes = new Set<string>();
  let maxInternal = 107520;

  for (const r of posRows) {
    if (r.easystore_variant_id != null) {
      byVariantId.set(Number(r.easystore_variant_id), r);
    }
    const handleVarKey = `${r.handle ?? ""}\n${r.variant_name ?? ""}`;
    if (!byHandleVariant.has(handleVarKey)) byHandleVariant.set(handleVarKey, []);
    byHandleVariant.get(handleVarKey)!.push(r);

    const hKey = r.handle ?? "";
    if (hKey) {
      if (!byHandle.has(hKey)) byHandle.set(hKey, []);
      byHandle.get(hKey)!.push(r);
    }

    const nameVarKey = `${r.name ?? ""}\n${r.variant_name ?? ""}`;
    if (!byNameVariant.has(nameVarKey)) byNameVariant.set(nameVarKey, []);
    byNameVariant.get(nameVarKey)!.push(r);

    if (r.barcode) {
      usedBarcodes.add(String(r.barcode));
      if (/^\d{6}$/.test(String(r.barcode))) {
        maxInternal = Math.max(maxInternal, parseInt(String(r.barcode), 10));
      }
    }
    if (r.factory_barcode) {
      usedFactoryBarcodes.add(String(r.factory_barcode));
    }
  }
  const nextInternal = () => String(++maxInternal);

  const inserts: any[] = [];
  const updates: any[] = [];
  const inventoryRows: { id: string; es_inventory: number }[] = [];
  const warnings: string[] = [];
  const samples = {
    inserts: [] as any[],
    updates: [] as any[],
    barcode_upgrades: [] as any[],
    inventory_deltas: [] as any[],
    unmatched_pos_samples: [] as any[],
  };
  let esVariants = 0;
  let barcodeUpgrades = 0;
  let inventoryDeltas = 0;
  let backfilled = 0;
  let ambiguous = 0;
  let duplicateClaimWarnings = 0;
  const seenVariantIds = new Set<number>();
  const claimedPosIds = new Set<string>();
  let costKnown = 0;

  for (const p of esProducts) {
    const collections: string[] = (p.collections ?? [])
      .map((c: any) => String(c?.name ?? "").trim())
      .filter((n: string, i: number, arr: string[]) => n !== "" && arr.indexOf(n) === i);
    const collection = collections[0] ?? "";
    const optionName = p.variant_types?.[0]?.name ?? "";
    const published = p.published_at != null;
    const variantsList = p.variants ?? [];
    const isSingleVariant = variantsList.length === 1;

    for (const v of variantsList) {
      esVariants++;
      const cost = esCost(v);
      if (cost != null) costKnown++;
      seenVariantIds.add(v.id);
      const variantName = v.name ?? "";
      const img = (p.images ?? []).find((i: any) => i.id === v.image_id) ??
        (p.images ?? [])[0];
      const desired: Record<string, any> = {
        handle: p.handle ?? "",
        name: p.name ?? "",
        variant_name: variantName,
        option_name: optionName,
        price: parseFloat(v.price ?? "0") || 0,
        sku: v.sku ?? "",
        image_url: img?.url ?? "",
        collection,
        collections,
        published,
        enabled: v.is_enabled !== false,
        easystore_product_id: p.id,
        easystore_variant_id: v.id,
        cost_price: cost,
      };
      const esBarcode = (v.barcode ?? "").trim();
      const esInventory = v.inventory_quantity ?? 0;

      // Match existing POS row with Fallbacks
      let row = byVariantId.get(v.id);

      // Fallback 1: handle + variant_name
      if (!row) {
        const allCands = byHandleVariant.get(`${desired.handle}\n${variantName}`) ?? [];
        const cands = allCands
          .filter((r) => r.easystore_variant_id == null && !claimedPosIds.has(r.id));
        if (cands.length === 1) {
          row = cands[0];
        } else if (cands.length > 1) {
          ambiguous++;
          if (warnings.length < 30) {
            warnings.push(`ambiguous match (handle+variant): ${desired.handle} / ${variantName} (${cands.length} POS rows)`);
          }
          continue;
        } else if (allCands.length > 0 && allCands.every((r) => claimedPosIds.has(r.id))) {
          // Duplicate listing: another EasyStore variant already claimed this POS row
          duplicateClaimWarnings++;
          if (warnings.length < 30) {
            warnings.push(`duplicate listing skipped: ${desired.handle} / ${variantName} already claimed by another EasyStore variant`);
          }
          continue;
        } else if (allCands.length === 1 && !claimedPosIds.has(allCands[0].id)) {
          // Product recreated in EasyStore (new variant id, same handle+variant):
          // reuse the existing POS row instead of inserting a duplicate.
          row = allCands[0];
        }
      }

      // Fallback 2: handle only (if single variant product)
      if (!row && isSingleVariant && desired.handle) {
        const cands = (byHandle.get(desired.handle) ?? [])
          .filter((r) => r.easystore_variant_id == null && !claimedPosIds.has(r.id));
        if (cands.length === 1) {
          row = cands[0];
        }
      }

      // Fallback 3: name + variant_name
      if (!row && desired.name) {
        const cands = (byNameVariant.get(`${desired.name}\n${variantName}`) ?? [])
          .filter((r) => r.easystore_variant_id == null && !claimedPosIds.has(r.id));
        if (cands.length === 1) {
          row = cands[0];
        }
      }

      // Fallback 4: multi-option products. The POS CSV import kept only the
      // Option1 value as variant_name, while the EasyStore variant name joins
      // options with ", " (e.g. "復古小花 和紙, 分裝 100cm"). Match handle +
      // first segment, disambiguate by price, then inventory.
      if (!row && variantName.includes(", ")) {
        const firstSeg = variantName.split(", ")[0];
        const cands = (byHandleVariant.get(`${desired.handle}\n${firstSeg}`) ?? [])
          .filter((r) => r.easystore_variant_id == null && !claimedPosIds.has(r.id));
        if (cands.length === 1) {
          row = cands[0];
        } else if (cands.length > 1) {
          const byPrice = cands.filter((r) => eq(r.price, desired.price));
          if (byPrice.length === 1) {
            row = byPrice[0];
          } else {
            const pool = byPrice.length > 1 ? byPrice : cands;
            const byInv = pool.filter((r) => (r.inventory ?? 0) === esInventory);
            row = (byInv.length ? byInv : pool)[0];
          }
        }
      }

      if (row) {
        // Check for duplicate claims (two ES variants mapping to same POS row)
        if (claimedPosIds.has(row.id)) {
          duplicateClaimWarnings++;
          if (warnings.length < 30) {
            warnings.push(`duplicate claim conflict: ES variant ID ${v.id} (${desired.handle}/${variantName}) tried to claim POS id ${row.id} which was already claimed.`);
          }
          continue;
        }
        claimedPosIds.add(row.id);

        const patch: Record<string, any> = { id: row.id, handle: row.handle, name: row.name, barcode: row.barcode };
        let changed = false;
        for (const k of Object.keys(desired)) {
          if (!eq(row[k], desired[k])) {
            patch[k] = desired[k];
            changed = true;
            if (k === "easystore_variant_id") backfilled++;
          }
        }
        // Manufacturer barcode from EasyStore goes to factory_barcode;
        // the internal barcode is never replaced. Empty EasyStore field
        // leaves a manually scanned factory_barcode untouched.
        if (esBarcode && esBarcode !== (row.factory_barcode ?? "")) {
          if (!usedFactoryBarcodes.has(esBarcode) && !usedBarcodes.has(esBarcode)) {
            if (row.factory_barcode) usedFactoryBarcodes.delete(String(row.factory_barcode));
            usedFactoryBarcodes.add(esBarcode);
            patch.factory_barcode = esBarcode;
            changed = true;
            barcodeUpgrades++;
            if (samples.barcode_upgrades.length < 10) {
              samples.barcode_upgrades.push({ handle: desired.handle, variant_name: variantName, from: row.factory_barcode ?? "", to: esBarcode });
            }
          } else if (warnings.length < 30) {
            warnings.push(`duplicate JAN ${esBarcode} on ${desired.handle}/${variantName}, factory_barcode not set`);
          }
        }
        // Inventory: hand the EasyStore figure to the database, which applies
        // the difference from last_easystore_inventory under a row lock.
        if (row.last_easystore_inventory == null || row.last_easystore_inventory !== esInventory) {
          inventoryRows.push({ id: row.id, es_inventory: esInventory });
          if (row.last_easystore_inventory != null) {
            inventoryDeltas++;
            if (samples.inventory_deltas.length < 10) {
              const delta = esInventory - row.last_easystore_inventory;
              samples.inventory_deltas.push({ handle: desired.handle, variant_name: variantName, pos_inventory: row.inventory, delta, new_pos_inventory: (row.inventory ?? 0) + delta });
            }
          }
        }
        if (changed) {
          updates.push(patch);
          if (samples.updates.length < 10) {
            const fields = Object.keys(patch).filter((k) => !["id", "handle", "name", "barcode"].includes(k));
            samples.updates.push({ handle: desired.handle, variant_name: variantName, fields });
          }
        }
      } else {
        // New product variant -> insert. Internal barcode always;
        // manufacturer barcode (if any) goes to factory_barcode.
        const barcode = nextInternal();
        let factoryBarcode: string | null = null;
        if (esBarcode) {
          if (!usedFactoryBarcodes.has(esBarcode) && !usedBarcodes.has(esBarcode)) {
            factoryBarcode = esBarcode;
            usedFactoryBarcodes.add(esBarcode);
          } else if (warnings.length < 30) {
            warnings.push(`duplicate JAN ${esBarcode} on new ${desired.handle}/${variantName}, factory_barcode not set`);
          }
        }
        usedBarcodes.add(barcode);
        const rec: Record<string, any> = {
          ...desired,
          barcode,
          factory_barcode: factoryBarcode,
          inventory: esInventory,
          last_easystore_inventory: esInventory,
        };
        inserts.push(rec);
        if (samples.inserts.length < 30) {
          samples.inserts.push({ handle: rec.handle, name: rec.name, variant_name: variantName, barcode, price: rec.price, inventory: esInventory, collection });
        }
      }
    }
  }

  const missingOnline = posRows.filter(
    (r) => r.easystore_variant_id != null && !seenVariantIds.has(Number(r.easystore_variant_id)),
  );

  // Collect unmatched POS samples for debugging (up to 30)
  for (const r of posRows) {
    if (r.easystore_variant_id == null && !claimedPosIds.has(r.id)) {
      if (samples.unmatched_pos_samples.length < 30) {
        samples.unmatched_pos_samples.push({
          id: r.id,
          handle: r.handle,
          name: r.name,
          variant_name: r.variant_name,
          barcode: r.barcode,
        });
      }
    }
  }

  let aborted = false;
  // Safety protection: if inserts exceed 50 in real run, abort
  if (!dryRun && inserts.length > 50) {
    aborted = true;
    warnings.push(`SAFETY ABORT: Inserts count (${inserts.length}) exceeded safety threshold of 50. Write operation cancelled.`);
  }

  const summary: Record<string, any> = {
    dry_run: dryRun,
    aborted,
    easystore_products: esProducts.length,
    easystore_variants: esVariants,
    pos_rows_before: posRows.length,
    inserts: inserts.length,
    updates: updates.length,
    barcode_upgrades: barcodeUpgrades,
    inventory_deltas: inventoryDeltas,
    backfilled_variant_ids: backfilled,
    ambiguous_skipped: ambiguous,
    duplicate_claim_warnings: duplicateClaimWarnings,
    pos_rows_missing_online: missingOnline.length,
    cost_price_known: costKnown,
    warnings,
    samples,
  };

  if (!dryRun && !aborted) {
    if (inserts.length) await writeBatch("POST", "products", inserts);
    if (updates.length) {
      // PostgREST bulk upsert requires identical keys in every object
      // (PGRST102), but patches only carry changed fields. Group patches
      // by key-set signature and send each group separately.
      const groups = new Map<string, any[]>();
      for (const patch of updates) {
        const sig = Object.keys(patch).sort().join(",");
        if (!groups.has(sig)) groups.set(sig, []);
        groups.get(sig)!.push(patch);
      }
      for (const group of groups.values()) {
        await writeBatch("POST", "products?on_conflict=id", group, {
          "Prefer": "resolution=merge-duplicates",
        });
      }
    }
    // Inventory last, after any backfilled easystore_variant_id is written.
    for (let i = 0; i < inventoryRows.length; i += 500) {
      const r = await rpc("apply_easystore_inventory", { p_rows: inventoryRows.slice(i, i + 500) });
      summary.inventory_applied = (summary.inventory_applied ?? 0) + (r?.applied ?? 0);
      summary.inventory_baselined = (summary.inventory_baselined ?? 0) + (r?.baselined ?? 0);
    }
  }
  summary.duration_ms = Date.now() - started;
  return summary;
}

// Remember when the last full sync ran and how it went (shown in the POS sync dialog).
async function recordSync(ok: boolean, source: string, note: string) {
  try {
    await rpc("easystore_record_sync", { p_ok: ok, p_source: source, p_note: note });
  } catch { /* never fail a sync just because the status could not be saved */ }
}

Deno.serve(async (req) => {
  const started = Date.now();
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }
  const secret = req.headers.get("x-sync-secret") ?? "";
  const isManual = SYNC_SECRET !== "" && secret === SYNC_SECRET;
  let isCron = false;
  if (!isManual && secret !== "") {
    try {
      isCron = (await rpc("easystore_check_cron_secret", { p_secret: secret })) === true;
    } catch { /* treat as unauthorized */ }
  }
  if (!isManual && !isCron) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  let dryRun = false;
  let requested = "";
  try {
    const body = await req.json();
    dryRun = body?.dry_run === true;
    requested = typeof body?.mode === "string" ? body.mode : "";
  } catch { /* empty body = real run */ }
  let mode = requested === "push" ? "push" : "full";
  if (isCron) {
    // Scheduled calls never dry-run; anything but an explicit "full" is push-only.
    dryRun = false;
    mode = requested === "full" ? "full" : "push";
  }

  // Dry run touches nothing, so it needs no lock and pushes nothing.
  if (dryRun) {
    try {
      return jsonResponse(await pull(true, started));
    } catch (e: any) {
      return jsonResponse({ error: String(e?.message ?? e) }, 500);
    }
  }

  const owner = crypto.randomUUID();
  const leaseSeconds = mode === "push" ? 90 : 400;
  try {
    const got = await rpc("easystore_acquire_lock", { p_owner: owner, p_seconds: leaseSeconds });
    if (got !== true) {
      return jsonResponse({ error: "另一個官網同步正在執行中，請一兩分鐘後再試", busy: true }, 409);
    }
  } catch (e: any) {
    return jsonResponse({ error: String(e?.message ?? e) }, 500);
  }

  try {
    const push = await pushOutbox(started + (mode === "push" ? 50_000 : 30_000));
    if (mode === "push") {
      return jsonResponse({ mode, push, duration_ms: Date.now() - started });
    }
    const summary = await pull(false, started);
    summary.push = push;
    await recordSync(!summary.aborted, isCron ? "auto" : "manual",
      summary.aborted ? "安全保護：新增商品過多，已取消寫入"
        : `新增 ${summary.inserts}、更新 ${summary.updates}、庫存調整 ${summary.inventory_applied ?? 0}`);
    return jsonResponse(summary);
  } catch (e: any) {
    if (mode === "full") await recordSync(false, isCron ? "auto" : "manual", String(e?.message ?? e));
    return jsonResponse({ error: String(e?.message ?? e) }, 500);
  } finally {
    try {
      await rpc("easystore_release_lock", { p_owner: owner });
    } catch { /* lease expires on its own */ }
  }
});

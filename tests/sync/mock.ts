// 本機測試用：模擬 EasyStore API，並把 /rest/v1/* 轉給本機 PostgREST
const PGRST = Deno.env.get("PGRST_URL") ?? "http://127.0.0.1:3901";
const inv: Record<string, number> = { "9001": 10, "9002": 10 };
const calls: any[] = [];
let failVariant = "";

Deno.serve({ port: 3902 }, async (req) => {
  const url = new URL(req.url);
  if (url.pathname.startsWith("/rest/v1/")) {
    const target = PGRST + url.pathname.slice("/rest/v1".length) + url.search;
    const headers = new Headers(req.headers);
    headers.delete("host");
    const body = ["GET", "HEAD"].includes(req.method) ? undefined : await req.arrayBuffer();
    const res = await fetch(target, { method: req.method, headers, body });
    const buf = [204, 304].includes(res.status) ? null : await res.arrayBuffer();
    return new Response(buf, { status: res.status, headers: res.headers });
  }
  if (url.pathname === "/mock/state") return Response.json({ inv, calls });
  if (url.pathname === "/mock/set") {
    const b = await req.json();
    Object.assign(inv, b.inv ?? {});
    if (b.failVariant !== undefined) failVariant = b.failVariant;
    return Response.json({ ok: true });
  }
  if (req.headers.get("EasyStore-Access-Token") !== "test-token") return new Response("bad token", { status: 401 });
  if (url.pathname === "/api/3.0/locations.json") {
    return Response.json({ locations: [{ id: 55, is_primary: false }, { id: 77, is_primary: true }] });
  }
  if (url.pathname === "/api/4.0/inventory_levels/adjust.json" && req.method === "PUT") {
    const b = await req.json();
    calls.push(b);
    if (String(b.variant_id) === failVariant) return new Response("variant not found", { status: 404 });
    if (b.location_id !== 77) return new Response("wrong location", { status: 422 });
    inv[String(b.variant_id)] = (inv[String(b.variant_id)] ?? 0) + b.adjustment_quantity;
    return Response.json({ inventory_level: { variant_id: b.variant_id, inventory_quantity: inv[String(b.variant_id)] } });
  }
  if (url.pathname === "/api/3.0/products.json") {
    const v = (id: number, name: string, price: string, cost_price: string | null = null) => ({ id, name: "", price, cost_price, sku: "", barcode: "", is_enabled: true, inventory_quantity: inv[String(id)] });
    return Response.json({
      page_count: 1,
      products: [
        { id: 1, handle: "pencil", name: "鉛筆", published_at: "x", collections: [], variant_types: [], images: [], variants: [v(9001, "鉛筆", "65", "32.5")] },
        { id: 2, handle: "tape", name: "紙膠帶", published_at: "x", collections: [{ name: "NEW 新品" }, { name: "◆ 紙膠帶" }], variant_types: [], images: [], variants: [v(9002, "紙膠帶", "99", "")] },
      ],
    });
  }
  return new Response("not found", { status: 404 });
});

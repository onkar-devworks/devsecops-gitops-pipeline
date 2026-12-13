"""HTTP entrypoint for orders-api."""

import logging
import time
from html import escape

from fastapi import FastAPI, HTTPException, Query, Request, Response
from fastapi.responses import HTMLResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from . import config
from .models import BuildInfo, Order, OrderCreate
from .store import OrderStore, StoreFullError

settings = config.load()
store = OrderStore(max_orders=settings.max_orders)
log = logging.getLogger("orders_api")

REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "route", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["route"])
ORDERS_CREATED = Counter("orders_created_total", "Orders created")

app = FastAPI(title="orders-api", version=settings.version, docs_url="/docs", redoc_url=None)


@app.middleware("http")
async def security_headers_and_metrics(request: Request, call_next):
    start = time.perf_counter()
    response: Response = await call_next(request)
    route = request.scope.get("route")
    route_path = getattr(route, "path", "unmatched")
    LATENCY.labels(route_path).observe(time.perf_counter() - start)
    REQUESTS.labels(request.method, route_path, str(response.status_code)).inc()
    # Hardening headers, checked by the OWASP ZAP baseline scan after each deploy.
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Permissions-Policy"] = "geolocation=(), camera=(), microphone=()"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    response.headers["Cache-Control"] = "no-store"
    if not request.url.path.startswith("/docs") and request.url.path != "/openapi.json":
        response.headers["Content-Security-Policy"] = (
            "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; "
            "base-uri 'none'; form-action 'none'"
        )
    return response


@app.get("/healthz", include_in_schema=False)
def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/readyz", include_in_schema=False)
def readyz() -> dict[str, str]:
    return {"status": "ready"}


@app.get("/metrics", include_in_schema=False)
def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/version", response_model=BuildInfo)
def version() -> BuildInfo:
    return BuildInfo(
        app=settings.app_name,
        environment=settings.environment,
        version=settings.version,
        git_commit=settings.git_commit,
        image=settings.image,
    )


@app.post("/api/orders", response_model=Order, status_code=201)
def create_order(payload: OrderCreate) -> Order:
    try:
        order = store.create(payload)
    except StoreFullError:
        raise HTTPException(status_code=507, detail="order store is full") from None
    ORDERS_CREATED.inc()
    log.info("order created", extra={"order_id": order.id, "sku": order.sku})
    return order


@app.get("/api/orders", response_model=list[Order])
def list_orders(limit: int = Query(default=50, ge=1, le=200)) -> list[Order]:
    return store.list(limit)


@app.get("/api/orders/{order_id}", response_model=Order)
def get_order(order_id: str) -> Order:
    order = store.get(order_id)
    if order is None:
        raise HTTPException(status_code=404, detail="order not found")
    return order


@app.get("/", response_class=HTMLResponse, include_in_schema=False)
def index() -> str:
    """Small status page, so a deploy is easy to see in a browser."""
    rows = "".join(
        f"<tr><th>{escape(k)}</th><td><code>{escape(str(v))}</code></td></tr>"
        for k, v in version().model_dump().items()
    )
    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>orders-api</title>
<style>
body{{font-family:system-ui,sans-serif;background:#0f172a;color:#e2e8f0;margin:0;padding:48px}}
.card{{max-width:760px;margin:auto;background:#111827;border:1px solid #334155;border-radius:12px;padding:28px}}
h1{{margin:0 0 4px;font-size:26px}} p{{color:#94a3b8;margin:0 0 20px}}
table{{width:100%;border-collapse:collapse}} th,td{{text-align:left;padding:10px;border-top:1px solid #1f2937}}
th{{color:#94a3b8;font-weight:500;width:140px}} code{{color:#a7f3d0;word-break:break-all}}
.badge{{display:inline-block;background:#064e3b;color:#a7f3d0;border-radius:999px;padding:3px 10px;font-size:13px}}
</style></head>
<body><div class="card"><h1>orders-api</h1>
<p>Delivered by Jenkins + Argo CD. <span class="badge">{escape(settings.environment)}</span>
&nbsp;<span class="badge">{store.count()} orders</span></p>
<table>{rows}</table></div></body></html>"""

"""Thread-safe in-memory order store.

Kept deliberately simple: the project is about the delivery pipeline, not persistence.
"""

import threading
import uuid
from datetime import UTC, datetime

from .models import Order, OrderCreate


class StoreFullError(Exception):
    """Raised when the store reaches its configured capacity."""


class OrderStore:
    def __init__(self, max_orders: int) -> None:
        self._orders: dict[str, Order] = {}
        self._lock = threading.Lock()
        self._max = max_orders

    def create(self, data: OrderCreate) -> Order:
        with self._lock:
            if len(self._orders) >= self._max:
                raise StoreFullError
            order = Order(
                id=str(uuid.uuid4()),
                created_at=datetime.now(UTC),
                status="pending",
                **data.model_dump(),
            )
            self._orders[order.id] = order
            return order

    def get(self, order_id: str) -> Order | None:
        with self._lock:
            return self._orders.get(order_id)

    def list(self, limit: int = 50) -> list[Order]:
        with self._lock:
            return sorted(self._orders.values(), key=lambda o: o.created_at, reverse=True)[:limit]

    def count(self) -> int:
        with self._lock:
            return len(self._orders)

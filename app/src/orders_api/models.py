from datetime import datetime
from typing import Literal

from pydantic import BaseModel, Field


class OrderCreate(BaseModel):
    sku: str = Field(min_length=3, max_length=32, pattern=r"^[A-Z0-9-]+$")
    quantity: int = Field(ge=1, le=100)
    customer_email: str = Field(max_length=254, pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


class Order(OrderCreate):
    id: str
    status: Literal["pending", "paid", "shipped"]
    created_at: datetime


class BuildInfo(BaseModel):
    app: str
    environment: str
    version: str
    git_commit: str
    image: str

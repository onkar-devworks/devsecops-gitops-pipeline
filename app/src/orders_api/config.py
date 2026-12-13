"""Runtime settings, read once from the environment.

Build metadata (version, commit, image digest) is injected by the pipeline and the
GitOps overlay, so a running pod can always say exactly which build it is.
"""

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    app_name: str
    environment: str
    version: str
    git_commit: str
    image: str
    max_orders: int


def load() -> Settings:
    return Settings(
        app_name=os.getenv("APP_NAME", "orders-api"),
        environment=os.getenv("APP_ENV", "local"),
        version=os.getenv("APP_VERSION", "dev"),
        git_commit=os.getenv("GIT_COMMIT", "unknown"),
        image=os.getenv("APP_IMAGE", "unknown"),
        max_orders=int(os.getenv("MAX_ORDERS", "1000")),
    )

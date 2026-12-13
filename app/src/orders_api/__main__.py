"""`python -m orders_api` starts the server. Used as the container entrypoint."""

import os

import uvicorn

# The container must listen on the pod IP. Who can reach it is controlled by
# NetworkPolicy, so Bandit's B104 finding here is a reviewed exception.
LISTEN_ADDR = "0.0.0.0"  # nosec B104


def main() -> None:
    uvicorn.run(
        "orders_api.main:app",
        host=LISTEN_ADDR,
        port=int(os.getenv("PORT", "8080")),
        proxy_headers=False,
        server_header=False,
        access_log=True,
    )


if __name__ == "__main__":
    main()

# SPDX-License-Identifier: Apache-2.0
"""CLI entry point for xavier_lite server.

Wraps xavier_lite.server.app.run() with argparse so the server can be
launched as 'python -m xavier_lite.server.run' (used by start.sh and the
systemd unit).

Usage:
    python -m xavier_lite.server.run \\
        --model Qwen/Qwen2.5-7B-Instruct-AWQ \\
        --port 8000 \\
        --slots 4 \\
        --blocks 2048

Environment variables (overridden by CLI flags):
    XAVIER_LITE_HOST  bind address (default: 0.0.0.0)
    XAVIER_LITE_PORT  HTTP port (default: 8000)
"""

import argparse
import os
import sys


def main() -> int:
    parser = argparse.ArgumentParser(
        description="xavier_lite: PagedAttention-lite W4A16 inference server for Jetson AGX Xavier",
    )
    parser.add_argument(
        "--model",
        default=os.environ.get("XAVIER_LITE_MODEL", "Qwen/Qwen2.5-7B-Instruct-AWQ"),
        help="HuggingFace model id (default: %(default)s)",
    )
    parser.add_argument(
        "--host",
        default=os.environ.get("XAVIER_LITE_HOST", "0.0.0.0"),
        help="Bind address (default: %(default)s)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("XAVIER_LITE_PORT", "8000")),
        help="HTTP port (default: %(default)s)",
    )
    parser.add_argument(
        "--slots",
        type=int,
        default=int(os.environ.get("XAVIER_LITE_SLOTS", "4")),
        help="Concurrent request slots (default: %(default)s)",
    )
    parser.add_argument(
        "--blocks",
        type=int,
        default=int(os.environ.get("XAVIER_LITE_BLOCKS", "2048")),
        help="KV cache blocks; each block is block_size tokens across all layers "
        "(default: %(default)s, ~1 GB at fp16 for Gemma-2-9B-class config)",
    )
    parser.add_argument(
        "--max-tokens",
        type=int,
        default=int(os.environ.get("XAVIER_LITE_MAX_TOKENS", "2048")),
        help="Default max_new_tokens per request (default: %(default)s)",
    )
    parser.add_argument(
        "--api-key",
        default=os.environ.get("XAVIER_LITE_API_KEY"),
        help="Optional API key for /v1/* endpoints (no auth if unset)",
    )
    args = parser.parse_args()

    from xavier_lite.config import Config

    config = Config.from_dict(
        {
            "model": {"model_path": args.model},
            "engine": {
                "num_slots": args.slots,
                "max_blocks": args.blocks,
                "max_new_tokens": args.max_tokens,
            },
            "server": {
                "host": args.host,
                "port": args.port,
                "api_key": args.api_key,
            },
        }
    )

    print(
        f"[run] model={args.model} host={args.host}:{args.port} "
        f"slots={args.slots} blocks={args.blocks}",
        flush=True,
    )

    from xavier_lite.server.app import run as run_server

    run_server(config)
    return 0


if __name__ == "__main__":
    sys.exit(main())

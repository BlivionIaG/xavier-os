# SPDX-License-Identifier: Apache-2.0
"""FastAPI server: OpenAI-compatible HTTP API for xavier_lite.

Endpoints:
    POST /v1/chat/completions   - Chat completions (with messages array)
    POST /v1/completions        - Text completions
    GET  /v1/models             - List available models
    GET  /health                - Health check
    GET  /metrics               - Prometheus-format metrics

The model, tokenizer, KV cache, and scheduler are initialized in a
FastAPI `lifespan` context manager (replaces the deprecated
@app.on_event("startup") pattern, which does not fire reliably under
TestClient). Tests should use `with TestClient(app) as client:` so the
lifespan startup actually runs.
"""

import time
import uuid
import json
import asyncio
import torch
from contextlib import asynccontextmanager
from typing import Dict, List, Optional, Tuple

from xavier_lite.metrics import InferenceMetrics, render_prometheus
from xavier_lite.logging_config import get_logger

logger = get_logger("server")
_metrics = InferenceMetrics()

try:
    from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response
    from fastapi.middleware.cors import CORSMiddleware
    from fastapi.responses import StreamingResponse, JSONResponse
    from pydantic import BaseModel

    HAS_FASTAPI = True
except ImportError:
    HAS_FASTAPI = False


# Message format
class Message(BaseModel):
    role: str  # "system", "user", "assistant"
    content: str


class ChatCompletionRequest(BaseModel):
    model: str = "xavier-lite"
    messages: List[Message]
    max_tokens: Optional[int] = 2048
    temperature: Optional[float] = 0.7
    top_p: Optional[float] = 0.9
    stream: Optional[bool] = False
    stop: Optional[List[str]] = None
    n: Optional[int] = 1
    seed: Optional[int] = None
    presence_penalty: Optional[float] = 0.0
    frequency_penalty: Optional[float] = 0.0
    logit_bias: Optional[Dict[str, float]] = None
    user: Optional[str] = None


class CompletionRequest(BaseModel):
    model: str = "xavier-lite"
    prompt: str
    max_tokens: Optional[int] = 2048
    temperature: Optional[float] = 0.7
    top_p: Optional[float] = 0.9
    stream: Optional[bool] = False
    stop: Optional[List[str]] = None
    n: Optional[int] = 1
    best_of: Optional[int] = None
    seed: Optional[int] = None
    presence_penalty: Optional[float] = 0.0
    frequency_penalty: Optional[float] = 0.0
    logit_bias: Optional[Dict[str, float]] = None
    echo: Optional[bool] = False
    user: Optional[str] = None
    logprobs: Optional[int] = 0


def _init_engine(app: "FastAPI", config) -> None:
    """Load model + tokenizer, build KV cache, start scheduler.

    Separated from create_app so it can be called directly in tests
    (bypassing the lifespan event when TestClient is not available).
    """
    from xavier_lite.model.awq_loader import AWQModel
    from xavier_lite.engine.paged_kv_cache import PagedKVCache
    from xavier_lite.engine.scheduler import ContinuousBatchingScheduler
    from xavier_lite.tokenizer import Tokenizer

    logger.info(f"Loading tokenizer from {config.model.model_path}")
    tokenizer = Tokenizer(config.model.model_path)
    app.state.tokenizer = tokenizer

    logger.info(f"Loading model from {config.model.model_path}")
    model = AWQModel.from_hf(config.model.model_path, config.model)
    device = "cuda" if torch.cuda.is_available() else "cpu"
    model = model.to(device)
    app.state.model = model
    app.state.device = device

    kv_cache = PagedKVCache(
        num_layers=config.model.num_layers,
        num_kv_heads=config.model.num_kv_heads,
        head_dim=config.model.head_dim,
        num_blocks=config.engine.max_blocks,
        block_size=config.engine.block_size,
        device=device,
    )

    scheduler = ContinuousBatchingScheduler(
        model=model,
        kv_cache=kv_cache,
        num_slots=config.engine.num_slots,
        block_size=config.engine.block_size,
    )
    scheduler.tokenizer = tokenizer
    app.state.scheduler = scheduler
    app.state.kv_cache = kv_cache
    app.state.scheduler_task = asyncio.create_task(scheduler.run())
    _metrics.attach(scheduler=scheduler, kv_cache=kv_cache)
    logger.info(f"Engine initialized on {device}")


def _make_api_key_dependency(config):
    """Build a FastAPI dependency that enforces Bearer-token auth.

    If config.server.api_key is None, auth is disabled (no-op).
    Otherwise, the request must carry an "Authorization: Bearer <key>"
    header matching the configured key. Matching OpenAI's API.
    """
    expected = config.server.api_key

    async def verify_api_key(authorization: Optional[str] = Header(None)):
        if expected is None:
            return
        if not authorization:
            raise HTTPException(status_code=401, detail="Missing Authorization header")
        if not authorization.startswith("Bearer "):
            raise HTTPException(
                status_code=401, detail="Authorization header must start with 'Bearer '"
            )
        token = authorization[len("Bearer ") :].strip()
        if token != expected:
            raise HTTPException(status_code=401, detail="Invalid API key")

    return verify_api_key


def _logit_bias_int(bias: Optional[Dict[str, float]]) -> Optional[Dict[int, float]]:
    """Convert OpenAI-style logit_bias (string keys) to int keys.

    OpenAI's JSON uses string keys (since JSON object keys are strings),
    but the internal sampling API uses int keys.
    """
    if bias is None:
        return None
    return {int(k): float(v) for k, v in bias.items()}


def _compute_total_logprob(
    generated_tokens: List[int],
    token_logprobs: List[List[Tuple[int, float]]],
) -> float:
    """Compute the total log probability of a sequence from per-token top-k logprobs.

    For each generated token, finds its logprob in the top-k list and sums
    across all tokens. Used by best_of to score completions.
    """
    total = 0.0
    for token_id, per_token in zip(generated_tokens, token_logprobs):
        for tid, logprob in per_token:
            if tid == token_id:
                total += logprob
                break
    return total


def create_app(config) -> "FastAPI":
    """Create FastAPI app with the given config.

    Uses FastAPI's lifespan context manager (modern API) so startup runs
    under TestClient. Falls back to a no-op lifespan if FastAPI is missing
    so the module is importable for documentation/linting.
    """
    if not HAS_FASTAPI:
        raise ImportError("FastAPI required: pip install fastapi uvicorn pydantic")

    @asynccontextmanager
    async def lifespan(app: "FastAPI"):
        """Startup: init engine. Shutdown: stop scheduler cleanly."""
        _init_engine(app, config)
        try:
            yield
        finally:
            sched = getattr(app.state, "scheduler", None)
            if sched is not None:
                sched.stop()
            task = getattr(app.state, "scheduler_task", None)
            if task is not None and not task.done():
                task.cancel()
                try:
                    await task
                except (asyncio.CancelledError, Exception):
                    pass
            logger.info("Server shutdown complete")

    app = FastAPI(title="xavier_lite", version="0.1.0", lifespan=lifespan)
    app.add_middleware(
        CORSMiddleware,
        allow_origins=config.server.cors_origins,
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    app.state.config = config
    verify_api_key = _make_api_key_dependency(config)

    @app.get("/health")
    async def health():
        return {"status": "ok"}

    @app.get("/metrics")
    async def metrics():
        """Prometheus-format metrics for scraping."""
        return Response(content=render_prometheus(_metrics.snapshot()), media_type="text/plain")

    @app.get("/v1/models", dependencies=[Depends(verify_api_key)])
    async def list_models():
        return {
            "object": "list",
            "data": [
                {
                    "id": app.state.config.model.model_path,
                    "object": "model",
                    "created": int(time.time()),
                    "owned_by": "xavier-lite",
                }
            ],
        }

    @app.post("/v1/chat/completions", dependencies=[Depends(verify_api_key)])
    async def chat_completions(req: ChatCompletionRequest, request: Request):
        """OpenAI-compatible chat completions endpoint.

        Applies the tokenizer's chat template to the full message history
        (so system/user/assistant turns are formatted per the model's
        expectations), then dispatches to the shared completion handler.
        """
        tokenizer = getattr(app.state, "tokenizer", None)
        prompt_tokens: Optional[List[int]] = None
        if tokenizer is not None and req.messages:
            messages = [{"role": m.role, "content": m.content} for m in req.messages]
            prompt_tokens = tokenizer.apply_chat_template(
                messages, tokenize=True, add_generation_prompt=True
            )
        return await _handle_completion(
            app,
            prompt_tokens,
            req.max_tokens,
            req.temperature,
            req.top_p,
            req.stream,
            req.stop,
            req.n,
            req.seed,
            req.presence_penalty,
            req.frequency_penalty,
            _logit_bias_int(req.logit_bias),
        )

    @app.post("/v1/completions", dependencies=[Depends(verify_api_key)])
    async def completions(req: CompletionRequest, request: Request):
        """OpenAI-compatible text completions endpoint."""
        tokenizer = getattr(app.state, "tokenizer", None)
        prompt_tokens: Optional[List[int]] = None
        if tokenizer is not None:
            prompt_tokens = tokenizer.encode(req.prompt)
        return await _handle_completion(
            app,
            prompt_tokens,
            req.max_tokens,
            req.temperature,
            req.top_p,
            req.stream,
            req.stop,
            req.n,
            req.seed,
            req.presence_penalty,
            req.frequency_penalty,
            _logit_bias_int(req.logit_bias),
            req.echo,
            req.logprobs or 0,
            req.best_of,
        )

    return app


async def _generate_one_completion(
    app,
    prompt_tokens: List[int],
    max_tokens: int,
    temperature: float,
    top_p: float,
    stop: Optional[List[str]],
    tokenizer,
    gen_id_prefix: str,
    seed: Optional[int] = None,
    presence_penalty: float = 0.0,
    frequency_penalty: float = 0.0,
    logit_bias: Optional[Dict[int, float]] = None,
    logprobs: int = 0,
):
    """Generate one completion; returns (text, finish_reason, num_tokens, token_logprobs)."""
    from xavier_lite.engine.scheduler import GenerationRequest

    gen_req = GenerationRequest(
        request_id=f"{gen_id_prefix}-{uuid.uuid4().hex[:6]}",
        prompt_tokens=prompt_tokens,
        max_new_tokens=max_tokens or 2048,
        temperature=temperature or 0.7,
        top_p=top_p or 0.9,
        seed=seed,
        presence_penalty=presence_penalty,
        frequency_penalty=frequency_penalty,
        logit_bias=logit_bias,
        logprobs=logprobs,
    )
    generated: List[int] = []
    event = asyncio.Event()

    async def on_token(token_id):
        generated.append(token_id)
        if len(generated) >= gen_req.max_new_tokens:
            event.set()

    gen_req.on_token = on_token
    app.state.scheduler.submit(gen_req)
    try:
        await asyncio.wait_for(event.wait(), timeout=300.0)
    except asyncio.TimeoutError:
        gen_req.finish_reason = "timeout"

    if tokenizer is not None:
        text = tokenizer.decode(generated)
    else:
        text = f"[{len(generated)} tokens generated]"

    if stop and text:
        for s in stop:
            if s in text:
                text = text[: text.index(s)]
                gen_req.finish_reason = "stop"
                break

    total_logprob = _compute_total_logprob(
        gen_req.generated_tokens, gen_req.generated_token_logprobs
    )
    return (
        text,
        gen_req.finish_reason or "length",
        len(generated),
        gen_req.generated_token_logprobs,
        total_logprob,
    )


async def _handle_completion(
    app,
    prompt_tokens: Optional[List[int]],
    max_tokens: int,
    temperature: float,
    top_p: float,
    stream: bool,
    stop: Optional[List[str]],
    n: int = 1,
    seed: Optional[int] = None,
    presence_penalty: float = 0.0,
    frequency_penalty: float = 0.0,
    logit_bias: Optional[Dict[int, float]] = None,
    echo: bool = False,
    logprobs: int = 0,
    best_of: Optional[int] = None,
):
    """Handle a completion request (shared logic for chat + text).

    Args:
        prompt_tokens: Pre-tokenized prompt (e.g. chat-template-applied).
            If None, uses a fallback token sequence so the engine still runs.
        n: Number of independent completions to return (default 1).
            All n completions run in parallel via asyncio.gather if the
            scheduler has enough slots. n=1 with stream=true only.
        seed: Random seed for reproducibility. Each completion in the n
            group gets a distinct seed (seed, seed+1, ...) so they diverge
            even with the same seed.
        presence_penalty: OpenAI-style presence penalty (-2.0 to 2.0).
        frequency_penalty: OpenAI-style frequency penalty (-2.0 to 2.0).
        logit_bias: dict mapping token_id -> bias value. OpenAI-style
            logit bias (-100 to 100; -100 bans, 100 forces).
        echo: If True, prepend the decoded prompt to each choice's text.
        logprobs: OpenAI-style top-k logprobs (0 = disabled, 1-5 for
            top-k). Returns the top-k log probabilities for each generated
            token in the response.
        best_of: OpenAI-style "best of N" — generates `best_of` completions
            server-side and returns the top `n` by total log probability.
            Must be >= n. None = same as n.
    """
    from xavier_lite.engine.scheduler import GenerationRequest

    if not hasattr(app.state, "scheduler") or app.state.scheduler is None:
        raise HTTPException(status_code=503, detail="Server not ready: scheduler not initialized")

    if prompt_tokens is None:
        prompt_tokens = [1, 2, 3, 4, 5]

    if n < 1:
        raise HTTPException(status_code=400, detail="n must be >= 1")
    if stream and n > 1:
        raise HTTPException(status_code=400, detail="n>1 not supported with stream=true")
    if best_of is not None and best_of < n:
        raise HTTPException(status_code=400, detail="best_of must be >= n")

    request_id = f"cmpl-{uuid.uuid4().hex[:8]}"
    tokenizer = getattr(app.state, "tokenizer", None)

    if stream:
        gen_req = GenerationRequest(
            request_id=request_id,
            prompt_tokens=prompt_tokens,
            max_new_tokens=max_tokens or 2048,
            temperature=temperature or 0.7,
            top_p=top_p or 0.9,
            seed=seed,
            presence_penalty=presence_penalty,
            frequency_penalty=frequency_penalty,
            logit_bias=logit_bias,
            logprobs=logprobs,
        )
        return StreamingResponse(_stream_response(app, gen_req), media_type="text/event-stream")

    n_to_generate = best_of if (best_of is not None and best_of > n) else n

    start = time.perf_counter()
    results = await asyncio.gather(
        *[
            _generate_one_completion(
                app,
                prompt_tokens,
                max_tokens,
                temperature,
                top_p,
                stop,
                tokenizer,
                request_id,
                seed=(seed + i) if seed is not None else None,
                presence_penalty=presence_penalty,
                frequency_penalty=frequency_penalty,
                logit_bias=logit_bias,
                logprobs=logprobs,
            )
            for i in range(n_to_generate)
        ]
    )

    if n_to_generate > n:
        results = sorted(results, key=lambda r: r[4], reverse=True)[:n]

    choices = []
    total_generated = 0
    prompt_text = tokenizer.decode(prompt_tokens) if (echo and tokenizer is not None) else ""
    for i, (text, finish_reason, num_tokens, token_logprobs, _total_logprob) in enumerate(results):
        if echo:
            text = prompt_text + text
        choice = {"text": text, "index": i, "finish_reason": finish_reason}
        if logprobs > 0 and token_logprobs:
            choice["logprobs"] = {
                "top_logprobs": [
                    {str(tid): logprob for tid, logprob in per_token}
                    for per_token in token_logprobs
                ]
            }
        choices.append(choice)
        total_generated += num_tokens

    duration_s = time.perf_counter() - start
    _metrics.record_request(
        prompt_tokens=len(prompt_tokens),
        generated_tokens=total_generated,
        duration_s=duration_s,
    )

    return JSONResponse(
        {
            "id": request_id,
            "object": "text_completion",
            "created": int(time.time()),
            "model": app.state.config.model.model_path,
            "choices": choices,
            "usage": {
                "prompt_tokens": len(prompt_tokens),
                "completion_tokens": total_generated,
                "total_tokens": len(prompt_tokens) + total_generated,
            },
        }
    )


async def _stream_response(app, gen_req):
    """SSE streaming response generator.

    The scheduler generates tokens asynchronously and calls ``on_token``
    on the request. We bridge that to the SSE generator via an
    ``asyncio.Queue``: ``on_token`` puts token IDs on the queue, and
    the generator yields one SSE event per token. When the scheduler
    sets ``finish_reason`` (or max_new_tokens is reached), we emit a
    final event with ``finish_reason`` and the ``[DONE]`` sentinel.
    """
    queue: asyncio.Queue = asyncio.Queue()
    tokenizer = getattr(app.state, "tokenizer", None)

    async def on_token(token_id):
        await queue.put(token_id)

    gen_req.on_token = on_token
    app.state.scheduler.submit(gen_req)

    request_id = gen_req.request_id
    model_path = app.state.config.model.model_path
    n = 0
    while True:
        try:
            token_id = await asyncio.wait_for(queue.get(), timeout=0.1)
        except asyncio.TimeoutError:
            if gen_req.finish_reason is not None:
                break
            continue
        n += 1
        if tokenizer is not None:
            text = tokenizer.decode([token_id])
        else:
            text = f"[token_{token_id}]"
        data = {
            "id": request_id,
            "object": "text_completion",
            "created": int(time.time()),
            "choices": [{"text": text, "index": 0}],
        }
        yield f"data: {json.dumps(data)}\n\n"
        if n >= gen_req.max_new_tokens:
            break

    final_data = {
        "id": request_id,
        "object": "text_completion",
        "created": int(time.time()),
        "choices": [{"text": "", "index": 0, "finish_reason": gen_req.finish_reason or "length"}],
        "model": model_path,
    }
    yield f"data: {json.dumps(final_data)}\n\n"
    yield "data: [DONE]\n\n"


def run(config):
    """Run the HTTP server (blocking)."""
    import uvicorn

    app = create_app(config)
    uvicorn.run(app, host=config.server.host, port=config.server.port)

# SPDX-License-Identifier: Apache-2.0
"""Continuous batching scheduler.

Manages multiple concurrent request slots, each with its own generation state.
Runs forward pass for all active slots in a single batched call.
"""

import asyncio
from dataclasses import dataclass, field
from typing import List, Optional, Dict, Any, Tuple
from enum import Enum

import torch


class SlotState(Enum):
    EMPTY = "empty"
    PREFILL = "prefill"  # Processing input prompt
    DECODE = "decode"  # Generating tokens
    FINISHED = "finished"


@dataclass
class GenerationRequest:
    """A single generation request from a user."""

    request_id: str
    prompt_tokens: List[int]
    max_new_tokens: int = 2048
    temperature: float = 0.7
    top_p: float = 0.9
    top_k: int = 40
    stop_tokens: List[int] = field(default_factory=list)
    generated_tokens: List[int] = field(default_factory=list)
    generated_token_logprobs: List[List[Tuple[int, float]]] = field(default_factory=list)
    finish_reason: Optional[str] = None
    on_token: Optional[Any] = None
    tokenizer: Optional[Any] = None
    seed: Optional[int] = None
    presence_penalty: float = 0.0
    frequency_penalty: float = 0.0
    logit_bias: Optional[Dict[int, float]] = None
    logprobs: int = 0


@dataclass
class Slot:
    """A single generation slot in the scheduler."""

    slot_id: int
    state: SlotState = SlotState.EMPTY
    request: Optional[GenerationRequest] = None
    # Position in the sequence (for RoPE)
    seq_pos: int = 0


class ContinuousBatchingScheduler:
    """Continuous batching scheduler with N concurrent slots.

    Iteration loop:
        1. Assign pending requests to free slots
        2. Build batched input tensor (all active slots, 1 token each for decode)
        3. Run forward pass on the batched input
        4. Sample next token for each slot
        5. Append tokens, check stop conditions
        6. Free finished slots
        7. Yield generated tokens via callbacks
    """

    def __init__(self, model, kv_cache, num_slots: int = 4, block_size: int = 16):
        self.model = model  # AWQModel
        self.kv_cache = kv_cache  # PagedKVCache
        self.num_slots = num_slots
        self.block_size = block_size
        self.slots: List[Slot] = [Slot(slot_id=i) for i in range(num_slots)]
        # Request queue (asyncio)
        self.request_queue: asyncio.Queue = asyncio.Queue()
        # Active requests
        self.active_requests: Dict[str, GenerationRequest] = {}
        # Stop event
        self._stop = False

    def submit(self, request: GenerationRequest) -> None:
        """Submit a new generation request (non-blocking)."""
        self.request_queue.put_nowait(request)

    async def run(self) -> None:
        """Main scheduler loop. Runs until stop() is called."""
        while not self._stop:
            # 1. Assign pending requests to free slots
            await self._assign_pending()
            # 2. Get active slots
            active_slots = [
                s for s in self.slots if s.state in (SlotState.PREFILL, SlotState.DECODE)
            ]
            if not active_slots:
                await asyncio.sleep(0.001)  # 1ms idle
                continue
            # 3-5. Run forward pass + sample + update
            await self._step(active_slots)
            # 6. Yield to event loop
            await asyncio.sleep(0)

    async def _assign_pending(self) -> None:
        """Assign pending requests to free slots."""
        for slot in self.slots:
            if slot.state == SlotState.EMPTY and not self.request_queue.empty():
                try:
                    request = self.request_queue.get_nowait()
                except asyncio.QueueEmpty:
                    break
                slot.request = request
                slot.state = SlotState.PREFILL
                slot.seq_pos = 0
                # Allocate KV cache for this slot
                self.kv_cache.allocate_slot(slot.slot_id)
                self.active_requests[request.request_id] = request

    async def _step(self, active_slots: List[Slot]) -> None:
        """Run one iteration of forward + sample + update.

        Wires together batched_forward (logits) and batched_sample
        (token selection). When HAS_KERNELS is False, the forward path
        returns random logits and the sampling is exercised on those.
        """
        from xavier_lite.engine.forward import batched_forward
        from xavier_lite.engine.sampling import batched_sample_with_logprobs

        if not active_slots:
            return

        input_ids = torch.tensor(
            [
                s.request.prompt_tokens[-1]
                if s.state == SlotState.DECODE
                else s.request.prompt_tokens[0]
                for s in active_slots
            ],
            dtype=torch.long,
            device=self.model.device,
        )
        positions = torch.tensor(
            [s.seq_pos for s in active_slots],
            dtype=torch.long,
            device=input_ids.device,
        )

        try:
            logits = batched_forward(self.model, input_ids, positions, active_slots, self.kv_cache)
            temperatures = torch.tensor(
                [s.request.temperature for s in active_slots], device=logits.device
            )
            top_ks = torch.tensor(
                [s.request.top_k for s in active_slots], dtype=torch.long, device=logits.device
            )
            top_ps = torch.tensor([s.request.top_p for s in active_slots], device=logits.device)
            seeds = torch.tensor(
                [s.request.seed if s.request.seed is not None else -1 for s in active_slots],
                dtype=torch.long,
                device=logits.device,
            )
            presence_penalties = torch.tensor(
                [s.request.presence_penalty for s in active_slots], device=logits.device
            )
            frequency_penalties = torch.tensor(
                [s.request.frequency_penalty for s in active_slots], device=logits.device
            )
            generated_tokens_per_slot = [s.request.generated_tokens for s in active_slots]
            logit_biases_per_slot = [s.request.logit_bias for s in active_slots]
            top_logprobs_ks = torch.tensor(
                [s.request.logprobs for s in active_slots],
                dtype=torch.long,
                device=logits.device,
            )
            tokens, top_logprobs_per_slot = batched_sample_with_logprobs(
                logits,
                temperatures,
                top_ks,
                top_ps,
                seeds=seeds,
                presence_penalties=presence_penalties,
                frequency_penalties=frequency_penalties,
                generated_tokens_per_slot=generated_tokens_per_slot,
                logit_biases_per_slot=logit_biases_per_slot,
                top_logprobs_ks=top_logprobs_ks,
            )
        except Exception:
            for slot in active_slots:
                slot.request.finish_reason = "error"
                self._finish_slot(slot)
            return

        for i, slot in enumerate(active_slots):
            if slot.state == SlotState.PREFILL:
                slot.state = SlotState.DECODE
                slot.seq_pos = len(slot.request.prompt_tokens)
            token_id = int(tokens[i].item())
            slot.request.generated_tokens.append(token_id)
            if slot.request.logprobs > 0 and top_logprobs_per_slot[i]:
                slot.request.generated_token_logprobs.append(top_logprobs_per_slot[i])
            slot.seq_pos += 1
            if slot.request.on_token:
                await slot.request.on_token(token_id)
            if slot.request.tokenizer is not None:
                if token_id == slot.request.tokenizer.eos_token_id:
                    slot.request.finish_reason = "stop"
                    self._finish_slot(slot)
                    continue
            if len(slot.request.generated_tokens) >= slot.request.max_new_tokens:
                slot.request.finish_reason = "length"
                self._finish_slot(slot)

    def _finish_slot(self, slot: Slot) -> None:
        """Mark a slot as finished and free its KV cache.

        Resets the slot to EMPTY so _assign_pending can immediately reuse
        it for a queued request. The finished GenerationRequest stays in
        self.active_requests for the client to read final state (generated
        tokens, finish_reason).
        """
        self.kv_cache.free_slot(slot.slot_id)
        slot.state = SlotState.EMPTY
        slot.request = None

    def stop(self) -> None:
        """Stop the scheduler loop."""
        self._stop = True

    def get_slot_state(self, slot_id: int) -> SlotState:
        """Get the state of a slot."""
        return self.slots[slot_id].state

    def get_request(self, request_id: str) -> Optional[GenerationRequest]:
        """Get a request by ID."""
        return self.active_requests.get(request_id)


# TODO: Replace _step() with actual model integration:
#   from xavier_lite.engine.forward import batched_forward
#   from xavier_lite.engine.sampling import sample_token
#
#   async def _step(self, active_slots):
#       # 1. Build batched input
#       input_ids, positions = self._build_batch(active_slots)
#       # 2. Forward pass
#       logits = await batched_forward(
#           self.model, input_ids, positions, active_slots, self.kv_cache,
#       )
#       # 3. Sample
#       for i, slot in enumerate(active_slots):
#           token = sample_token(
#               logits[i],
#               slot.request.temperature,
#               slot.request.top_p,
#               slot.request.top_k,
#           )
#           slot.request.generated_tokens.append(token)
#           if slot.request.on_token:
#               await slot.request.on_token(token)
#           # 4. Update KV cache
#           # 5. Check stop conditions

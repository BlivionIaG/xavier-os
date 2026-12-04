# SPDX-License-Identifier: Apache-2.0
"""Paged KV cache for memory-efficient continuous batching.

Block-based KV cache: each slot has a page table mapping logical blocks to
physical blocks in a shared memory pool. Enables efficient memory sharing
and dynamic allocation.
"""

import torch
from typing import List, Tuple
from dataclasses import dataclass


@dataclass
class Block:
    """A single KV cache block holding `block_size` tokens."""

    block_id: int  # Physical block ID
    slot_id: int  # Owning slot
    ref_count: int = 1  # Reference count for sharing (future: beam search)


class PagedKVCache:
    """Paged KV cache for a single transformer layer.

    Memory layout (per layer):
        K cache: [num_blocks, block_size, num_kv_heads, head_dim] fp16
        V cache: [num_blocks, block_size, num_kv_heads, head_dim] fp16

    Total memory per layer = 2 * num_blocks * block_size * num_kv_heads * head_dim * 2 bytes

    For Gemma 2 9B (28 layers, 8 KV heads, 256 head_dim, 2048 blocks, 16 block_size):
        per_layer = 2 * 2048 * 16 * 8 * 256 * 2 = 256 MB
        total = 28 * 256 MB = 7 GB
    """

    def __init__(
        self,
        num_layers: int,
        num_kv_heads: int,
        head_dim: int,
        num_blocks: int = 2048,
        block_size: int = 16,
        dtype: torch.dtype = torch.float16,
        device: str = "cuda",
    ):
        self.num_layers = num_layers
        self.num_kv_heads = num_kv_heads
        self.head_dim = head_dim
        self.num_blocks = num_blocks
        self.block_size = block_size
        self.dtype = dtype
        self.device = device

        # Allocate K and V caches for all layers
        # Shape: [num_layers, num_blocks, block_size, num_kv_heads, head_dim]
        cache_shape = (num_layers, num_blocks, block_size, num_kv_heads, head_dim)
        self.k_cache = torch.zeros(cache_shape, dtype=dtype, device=device)
        self.v_cache = torch.zeros(cache_shape, dtype=dtype, device=device)

        # Block allocator
        self.free_blocks: List[int] = list(range(num_blocks - 1, -1, -1))  # LIFO
        self.allocated: dict = {}  # block_id -> Block

        # Per-slot page tables: slot_id -> [physical_block_id, ...]
        self.page_tables: dict = {}  # slot_id -> list of block_ids
        # Per-slot sequence lengths
        self.seq_lens: dict = {}  # slot_id -> int

    def allocate_slot(self, slot_id: int) -> None:
        """Initialize a new slot with empty page table."""
        if slot_id in self.page_tables:
            raise ValueError(f"Slot {slot_id} already allocated")
        self.page_tables[slot_id] = []
        self.seq_lens[slot_id] = 0

    def free_slot(self, slot_id: int) -> None:
        """Free all blocks owned by a slot."""
        if slot_id not in self.page_tables:
            return
        for block_id in self.page_tables[slot_id]:
            if block_id in self.allocated:
                del self.allocated[block_id]
            self.free_blocks.append(block_id)
        del self.page_tables[slot_id]
        del self.seq_lens[slot_id]

    def append_token(
        self, slot_id: int, layer_idx: int, k_new: torch.Tensor, v_new: torch.Tensor
    ) -> None:
        """Append a new token's K, V to the cache for a given layer.

        Args:
            slot_id: The slot to append to
            layer_idx: Which layer (0 to num_layers-1)
            k_new: [num_kv_heads, head_dim] - new K value
            v_new: [num_kv_heads, head_dim] - new V value
        """
        seq_len = self.seq_lens[slot_id]
        block_pos = seq_len % self.block_size

        if block_pos == 0 and layer_idx == 0:
            if not self.free_blocks:
                raise RuntimeError(
                    f"Out of KV cache blocks! Used {self.num_blocks}/{self.num_blocks}"
                )
            block_id = self.free_blocks.pop()
            self.allocated[block_id] = Block(block_id=block_id, slot_id=slot_id)
            self.page_tables[slot_id].append(block_id)

        block_id = self.page_tables[slot_id][-1]
        self.k_cache[layer_idx, block_id, block_pos] = k_new
        self.v_cache[layer_idx, block_id, block_pos] = v_new

        if layer_idx == 0:
            self.seq_lens[slot_id] += 1

    def get_kv_for_slot(self, slot_id: int, layer_idx: int) -> Tuple[torch.Tensor, torch.Tensor]:
        """Get all K, V for a slot at a given layer, as contiguous tensors.

        Returns:
            (K, V) each of shape [seq_len, num_kv_heads, head_dim]
        """
        seq_len = self.seq_lens[slot_id]
        if seq_len == 0:
            return (
                torch.empty(
                    0,
                    self.num_kv_heads,
                    self.head_dim,
                    dtype=self.dtype,
                    device=self.device,
                ),
                torch.empty(
                    0,
                    self.num_kv_heads,
                    self.head_dim,
                    dtype=self.dtype,
                    device=self.device,
                ),
            )

        page_table = self.page_tables[slot_id]
        # Gather blocks
        blocks = self.k_cache[
            layer_idx, page_table
        ]  # [num_blocks, block_size, num_kv_heads, head_dim]
        K = blocks.reshape(-1, self.num_kv_heads, self.head_dim)[:seq_len]
        blocks_v = self.v_cache[layer_idx, page_table]
        V = blocks_v.reshape(-1, self.num_kv_heads, self.head_dim)[:seq_len]
        return K, V

    def memory_mb(self) -> float:
        """Total memory usage in MB."""
        k_bytes = self.k_cache.numel() * self.k_cache.element_size()
        v_bytes = self.v_cache.numel() * self.v_cache.element_size()
        return (k_bytes + v_bytes) / (1024 * 1024)

    @property
    def blocks_used(self) -> int:
        return self.num_blocks - len(self.free_blocks)

    @property
    def blocks_free(self) -> int:
        return len(self.free_blocks)


# TODO: Replace the standard attention path with paged attention kernel:
#   from xavier_lite.kernels import flash_attn_v100
#   output = flash_attn_v100.paged_forward(
#       q, self.paged_kv.get_kv_for_slot(slot_id, layer_idx)[0],
#       self.paged_kv.get_kv_for_slot(slot_id, layer_idx)[1],
#       page_table=self.paged_kv.page_tables[slot_id],
#       block_size=self.paged_kv.block_size,
#   )
# This calls the native sm_72 paged GQA attention kernel (`xavier_kernels.cu`)
# with paged KV support. Avoids gathering blocks into contiguous tensors.

# SPDX-License-Identifier: Apache-2.0
"""Tokenizer wrapper for xavier_lite.

Uses the transformers library to tokenize/detokenize text.
Falls back to a simple character-level tokenizer if transformers is unavailable.
"""

import logging
from typing import List

logger = logging.getLogger(__name__)

# Try to import transformers
try:
    from transformers import AutoTokenizer

    HAS_TRANSFORMERS = True
except ImportError:
    HAS_TRANSFORMERS = False
    logger.warning("transformers not installed, using fallback tokenizer")


class Tokenizer:
    """Wrapper around HuggingFace tokenizer with fallback.

    Args:
        model_path: HuggingFace model ID or local path (e.g., "Qwen/Qwen2.5-7B-Instruct-AWQ")
        use_fast: Whether to use the fast tokenizer (Rust-based, faster)
    """

    def __init__(self, model_path: str, use_fast: bool = True):
        self.model_path = model_path
        if HAS_TRANSFORMERS:
            try:
                self._tokenizer = AutoTokenizer.from_pretrained(
                    model_path, use_fast=use_fast, trust_remote_code=True
                )
                logger.info(f"Loaded tokenizer from {model_path}")
                self._fallback = False
            except Exception as e:
                logger.warning(f"Failed to load tokenizer from {model_path}: {e}")
                logger.warning("Falling back to character-level tokenizer")
                self._tokenizer = None
                self._fallback = True
        else:
            self._tokenizer = None
            self._fallback = True

    def encode(self, text: str, add_special_tokens: bool = True) -> List[int]:
        """Tokenize text into a list of token IDs."""
        if not self._fallback:
            return self._tokenizer.encode(text, add_special_tokens=add_special_tokens)
        return self._fallback_encode(text)

    def decode(self, token_ids: List[int], skip_special_tokens: bool = True) -> str:
        """Detokenize a list of token IDs back to text."""
        if not self._fallback:
            return self._tokenizer.decode(token_ids, skip_special_tokens=skip_special_tokens)
        return self._fallback_decode(token_ids)

    def apply_chat_template(
        self,
        messages: List[dict],
        tokenize: bool = True,
        add_generation_prompt: bool = True,
    ) -> str:
        """Apply the model's chat template to format messages.

        Args:
            messages: List of {"role": ..., "content": ...} dicts
            tokenize: Whether to tokenize the result (returns List[int]) or return string
            add_generation_prompt: Whether to add the generation prompt at the end

        Returns:
            Formatted (and optionally tokenized) chat string
        """
        if not self._fallback:
            return self._tokenizer.apply_chat_template(
                messages, tokenize=tokenize, add_generation_prompt=add_generation_prompt
            )
        parts = []
        for msg in messages:
            role = msg["role"]
            content = msg["content"]
            parts.append(f"{role}: {content}")
        if add_generation_prompt:
            parts.append("assistant:")
        text = "\n".join(parts) + "\n"
        if tokenize:
            return self._fallback_encode(text)
        return text

    @property
    def vocab_size(self) -> int:
        """Vocabulary size."""
        if not self._fallback:
            return self._tokenizer.vocab_size
        return 256  # byte-level fallback

    @property
    def eos_token_id(self) -> int:
        """End-of-sequence token ID."""
        if not self._fallback:
            return self._tokenizer.eos_token_id
        return 0  # arbitrary for fallback

    @property
    def bos_token_id(self) -> int:
        """Beginning-of-sequence token ID."""
        if not self._fallback:
            return self._tokenizer.bos_token_id
        return 0

    @property
    def pad_token_id(self) -> int:
        """Padding token ID."""
        if not self._fallback:
            return self._tokenizer.pad_token_id
        return 0

    def _fallback_encode(self, text: str) -> List[int]:
        """Simple character-level encoding (one byte per token, 0-255)."""
        return [b for b in text.encode("utf-8", errors="replace")[:8192]]

    def _fallback_decode(self, token_ids: List[int]) -> str:
        """Decode byte-level token IDs back to text."""
        try:
            return bytes([t for t in token_ids if 0 <= t < 256]).decode("utf-8", errors="replace")
        except Exception:
            return ""

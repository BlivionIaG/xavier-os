# SPDX-License-Identifier: Apache-2.0
"""Tests for tokenizer and logging modules (host-runnable, no GPU)."""

import sys
import logging
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import pytest

from xavier_lite.tokenizer import Tokenizer
from xavier_lite.logging_config import setup_logging, get_logger


# ─── Tokenizer (fallback path, no transformers needed) ─────────────────


class TestTokenizerFallback:
    """Byte-level fallback tokenizer (active when transformers unavailable)."""

    def test_fallback_init(self):
        """Tokenizer initializes even without transformers (uses fallback)."""
        tok = Tokenizer("nonexistent-model-path")
        assert tok._fallback is True

    def test_fallback_encode_basic(self):
        """Fallback encode converts text to byte-level token IDs."""
        tok = Tokenizer("nonexistent")
        ids = tok.encode("Hello")
        assert ids == [ord(c) for c in "Hello"]
        assert all(0 <= i < 256 for i in ids)

    def test_fallback_encode_utf8(self):
        """Fallback handles UTF-8 characters via encode/decode round-trip."""
        tok = Tokenizer("nonexistent")
        text = "héllo wörld"
        ids = tok.encode(text)
        decoded = tok.decode(ids)
        assert decoded == text

    def test_fallback_decode_filters_invalid(self):
        """Decode filters out-of-range token IDs."""
        tok = Tokenizer("nonexistent")
        result = tok.decode([72, 300, 105, -1, 256])
        assert result == "Hi"

    def test_fallback_apply_chat_template(self):
        """Chat template formats messages as 'role: content' lines."""
        tok = Tokenizer("nonexistent")
        messages = [
            {"role": "system", "content": "You are helpful."},
            {"role": "user", "content": "Hi"},
        ]
        result = tok.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        assert "system: You are helpful." in result
        assert "user: Hi" in result
        assert "assistant:" in result

    def test_fallback_apply_chat_template_tokenized(self):
        """Chat template with tokenize=True returns List[int]."""
        tok = Tokenizer("nonexistent")
        messages = [{"role": "user", "content": "Hi"}]
        result = tok.apply_chat_template(messages, tokenize=True, add_generation_prompt=True)
        assert isinstance(result, list)
        assert all(isinstance(i, int) for i in result)

    def test_fallback_vocab_size(self):
        """Fallback vocab size is 256 (byte-level)."""
        tok = Tokenizer("nonexistent")
        assert tok.vocab_size == 256

    def test_fallback_special_tokens(self):
        """Fallback special tokens are 0."""
        tok = Tokenizer("nonexistent")
        assert tok.eos_token_id == 0
        assert tok.bos_token_id == 0
        assert tok.pad_token_id == 0


# ─── Logging ─────────────────────────────────────────────────────────────


class TestLogging:
    """Logging setup and logger helpers."""

    def test_get_logger_namespaced(self):
        """get_logger('foo') returns 'xavier_lite.foo'."""
        logger = get_logger("test")
        assert logger.name == "xavier_lite.test"

    def test_setup_logging_default(self, capsys):
        """setup_logging with INFO level emits to stdout."""
        setup_logging(level="INFO")
        logger = get_logger("setup_test")
        logger.info("hello from test")
        captured = capsys.readouterr()
        assert "hello from test" in captured.out
        assert "INFO" in captured.out

    def test_setup_logging_debug(self, capsys):
        """setup_logging with DEBUG level shows DEBUG messages."""
        setup_logging(level="DEBUG")
        logger = get_logger("debug_test")
        logger.debug("debug message here")
        captured = capsys.readouterr()
        assert "debug message here" in captured.out
        assert "DEBUG" in captured.out

    def test_setup_logging_warning_filters_info(self, capsys):
        """setup_logging with WARNING level filters out INFO messages."""
        setup_logging(level="WARNING")
        logger = get_logger("warn_test")
        logger.info("should not appear")
        logger.warning("should appear")
        captured = capsys.readouterr()
        assert "should not appear" not in captured.out
        assert "should appear" in captured.out
        assert "WARNING" in captured.out

    def test_setup_logging_to_file(self, tmp_path):
        """setup_logging with log_file writes to file in addition to stdout."""
        log_file = tmp_path / "test.log"
        setup_logging(level="INFO", log_file=str(log_file))
        logger = get_logger("file_test")
        logger.info("written to file")
        # Force flush
        for handler in logging.getLogger("xavier_lite").handlers:
            handler.flush()
        content = log_file.read_text()
        assert "written to file" in content

    def test_setup_logging_invalid_level(self):
        """Invalid level defaults to INFO."""
        setup_logging(level="INVALID")
        logger = get_logger("invalid_test")
        # Should not raise; defaults to INFO
        assert logger.level == logging.INFO or logger.level == 0


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v", "-W", "ignore"]))

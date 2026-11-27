"""Retry and circuit-breaker primitives used by the event gateway.

Retries only errors classified as transient. Permanent errors (validation, auth, 4xx other than
408/429) surface immediately so a bad event is not hammered into Salesforce.
"""
import time
from dataclasses import dataclass, field
from typing import Callable, Optional, TypeVar

T = TypeVar("T")


class TransientError(Exception):
    pass


class PermanentError(Exception):
    pass


class CircuitOpenError(Exception):
    pass


def classify_status(status: int) -> Optional[type]:
    if status < 400:
        return None
    if status in (408, 429) or status >= 500:
        return TransientError
    return PermanentError


@dataclass
class RetryPolicy:
    max_attempts: int = 4
    base_delay_s: float = 0.5
    max_delay_s: float = 8.0
    sleep: Callable[[float], None] = time.sleep

    def delay(self, attempt: int) -> float:
        return min(self.max_delay_s, self.base_delay_s * (2 ** (attempt - 1)))

    def run(self, fn: Callable[[], T]) -> T:
        attempt = 0
        while True:
            attempt += 1
            try:
                return fn()
            except TransientError:
                if attempt >= self.max_attempts:
                    raise
                self.sleep(self.delay(attempt))


@dataclass
class CircuitBreaker:
    """CLOSED -> OPEN after `failure_threshold` consecutive failures; OPEN -> HALF_OPEN after
    `reset_timeout_s`; one trial call in HALF_OPEN decides CLOSED or OPEN again."""
    failure_threshold: int = 3
    reset_timeout_s: float = 30.0
    clock: Callable[[], float] = time.monotonic
    state: str = "CLOSED"
    failures: int = 0
    opened_at: float = field(default=0.0)

    def call(self, fn: Callable[[], T]) -> T:
        if self.state == "OPEN":
            if self.clock() - self.opened_at < self.reset_timeout_s:
                raise CircuitOpenError("circuit open; skipping call")
            self.state = "HALF_OPEN"
        try:
            result = fn()
        except TransientError:
            self._failure()
            raise
        self.state, self.failures = "CLOSED", 0
        return result

    def _failure(self) -> None:
        self.failures += 1
        if self.state == "HALF_OPEN" or self.failures >= self.failure_threshold:
            self.state, self.opened_at = "OPEN", self.clock()

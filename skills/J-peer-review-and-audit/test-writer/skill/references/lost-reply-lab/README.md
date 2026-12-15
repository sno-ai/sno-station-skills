# Lost Reply Lab

A little gift from the LLMix work: a dependency-free, opt-in fixture for testing an HTTP client when its operation succeeds but its acknowledgement is lost. It complements test-writer and deliver: observe the effect at the destination, not just the exit status.

## Try it

With Python 3 on PATH, run from this directory:

```sh
python3 test_ack_loss.py
```

The demonstration uses real loopback HTTP connections, child processes and persisted files. Four functional tests passed locally on Python 3.13.5, including a second run before submission.

| Client behavior | Persisted effects | Client exit |
| --- | ---: | ---: |
| Retry after disconnect | 2 | 0 (acknowledged) |
| Report uncertainty, do not replay | 1 | 3 (unknown outcome) |
| Never call the server | 0 | 0 |

A fourth case verifies existing evidence is not overwritten.

## Test your own client

```sh
python3 ack_loss.py effects.jsonl -- python3 your_client.py
```

Use the provided ACK_LOSS_URL environment variable as the POST destination, and a fresh ledger filename per run. The server accepts POST /effect with a Content-Length header and a body up to 1 MiB. It persists an effect record and flushes it with fsync before deliberately closing the first connection without sending an HTTP response. Subsequent requests record another effect and receive a generic JSON HTTP 200 acknowledgement. After the child exits, the fixture reads the ledger back, emits ACK_LOSS_RECEIPT (effect count, child exit and ledger path), and returns the child exit status. The ledger records effect ordinals and request body digests, not request contents.

Declare the expected effect and client outcome before running. For a non-idempotent operation with uncertain completion, one observed write plus explicit uncertainty can distinguish correct handling from automatic replay. Zero writes plus exit zero is not evidence of execution. For an idempotent operation, use a destination that implements the real idempotency contract.

## Limits

This is a simulated destination, not proof of real provider effects, exactly-once execution or crash recovery. It intentionally does not deduplicate. Provider-specific clients may need a different success response envelope. The supplied command inherits the caller's environment and permissions; this is not a sandbox or firewall. Use trusted finite clients with appropriate timeouts and synthetic payloads only.

This reference is optional, not a new gate, skill trigger or mandatory Python dependency. Use it when the actual change concerns retrying writes or uncertain acknowledgements. It does not claim to exercise Sno or LLMix itself.

Inspired by [LLMix PR #384](https://github.com/sno-ai/llmix/pull/384).

# Queue System Architecture & 1M Job Scale Plan

This document details the complete architectural design, job lifecycle transitions, priority routing, scaling strategies for 1M+ jobs, and the configuration architecture of this distributed queue system.

---

## 1. Elaborated System Flow Diagram

The diagram below outlines the system design, detailing how incoming requests are seeded, routed, processed by workers, and handled under fail conditions. The email transmission logic is consolidated into a single mock execution step.

```mermaid
graph TD
    %% 1. INGESTION
    Client[Client / Load Test Trigger] -->|POST or GET /api/v1/system/queue/load-test| Controller[SystemController]
    Controller -->|Async Background Loop| Seeder[Massive Load Seeder]
    
    subgraph Backpressure_Ingestion [Ingestion & Backpressure Control]
        Seeder -->|Query pending count| CheckBP{Pending Jobs > 50,000?}
        CheckBP -->|Yes| PauseSeeder[Wait 2 Seconds]
        PauseSeeder --> Seeder
        CheckBP -->|No| Pipelining[Redis Pipeline: addBulk in 10k batches]
    end

    %% 2. QUEUEING
    Pipelining -->|10% OTPs| QC[(email-critical)]
    Pipelining -->|45% Standard| QN[(email-normal)]
    Pipelining -->|45% Bulk| QB[(email-bulk)]

    %% 3. PROCESSING
    QC -->|Poll: Concurrency 10| WC[Critical Workers]
    QN -->|Poll: Concurrency 30| WN[Normal Workers]
    QB -->|Poll: Concurrency 100| WB[Bulk Workers]

    subgraph Service_Execution [Unified Execution Step]
        WC & WN & WB -->|Execute Job| MockEmailSend[EmailSenderService: Mock Send Email<br/>- SES failover to SendGrid<br/>- SendGrid failover to Mailgun<br/>- Simulated failure rates]
    end

    %% 4. OUTCOMES
    MockEmailSend -->|Success| SuccessState[Completed State<br/>- Deleted from Redis via removeOnComplete]
    MockEmailSend -->|Throws Error| ErrorClassifier{Classify Failure}

    subgraph Error_Routing [Resilience & Job Routing]
        ErrorClassifier -->|Permanent Failure<br/>e.g. bounce, invalid address| RouteDLQ[Route to DLQ]
        
        ErrorClassifier -->|Transient Failure| CheckAttempts{Global Attempts >= 5?}
        CheckAttempts -->|Yes| RouteDLQ
        CheckAttempts -->|No| BackoffCalc[Backoff Calculation<br/>1000ms * 2^attempts + jitter]
        
        BackoffCalc -->|Queue delayed job| QR[(email-retry)]
        QR -->|Poll: Concurrency 5| WR[Retry Workers]
        WR --> MockEmailSend
        
        RouteDLQ -->|Enqueue| QDLQ[(email-dlq)]
    end

    subgraph Outage_Control [Queue Outage Safety]
        ErrorClassifier -->|Outage Error<br/>'All providers failed'| CircuitBreaker[Circuit Breaker Trips]
        CircuitBreaker -->|Pause source queue| QueuePause[Queue Paused for 15s]
        QueuePause -->|Timer completes| QueueResume[Queue Resumed]
    end

    %% Styling
    classDef queue fill:#e1f5fe,stroke:#0288d1,stroke-width:2px;
    classDef worker fill:#efebe9,stroke:#5d4037,stroke-width:2px;
    classDef action fill:#fff3e0,stroke:#ff9800,stroke-width:2px;
    classDef success fill:#e8f5e9,stroke:#2e7d32,stroke-width:2px;
    classDef error fill:#ffebee,stroke:#c62828,stroke-width:2px;
    
    class QC,QN,QB,QR,QDLQ queue;
    class WC,WN,WB,WR worker;
    class MockEmailSend,BackoffCalc,CircuitBreaker action;
    class SuccessState success;
    class QueuePause,QueueResume error;
```

---

## 2. In-Depth Architecture Details

### A. Scaling for 1,000,000+ Jobs (Throughput & Backpressure)
To handle a load test of 1M+ emails or other notification jobs without overwhelming Redis memory (which can cause server crashes), the ingestion flow enforces the following patterns:
1. **Batching / Pipelining**:
   Rather than performing individual database operations in a loop (which leads to 1,000,000 roundtrips), jobs are chunked into arrays of **10,000** and pushed to Redis using `addBulk`. This leverages Redis pipelining for faster ingestion speeds.
2. **Active Backpressure Throttling**:
   If jobs are pushed faster than workers can process them, the pending job queue will grow indefinitely and exceed memory capacity. To prevent this, the seeder queries the current size of the `email-bulk` queue. If the pending waiting count exceeds **50,000**, the seeder sleeps for **2 seconds** before generating the next batch.

---

### B. Priority & Queue Routing Design
Jobs are segregated into three distinct channel queues to avoid the "head-of-line blocking" problem (e.g., newsletters blocking OTP notifications):

* **`email-critical`** (Concurrency: 10, Limit: 100/sec): Used for transactional jobs (like OTPs or MFA verification) that must be processed immediately. Dedicated critical workers guarantee these execute with zero delay.
* **`email-normal`** (Concurrency: 30, Limit: 50/sec): Standard user notifications.
* **`email-bulk`** (Concurrency: 100, Limit: 200/sec): Marketing campaigns and newsletters. This queue is given a high worker concurrency pool to drain bulk jobs in parallel, but it is heavily throttled via rate limits to prevent provider rate-limit limits or outages.

---

### C. Job State Transitions

Within the BullMQ lifecycle, jobs move dynamically across states depending on execution results:

```
                  +--------+
                  | Active |
                  +---+----+
                      |
            +---------+---------+
            |                   |
       ( Success )         ( Failure )
            |                   |
            v                   v
     +------------+      +---------------+
     | Completed  |      | Error Classify|
     +------------+      +-------+-------+
     | Auto-clean |              |
     | from Redis |      +-------+-------+
     +------------+      |               |
                         v               v
                   ( Permanent )   ( Transient )
                         |               |
                         |        +------v------+
                         |        | Attempts>=5?|
                         |        +---+----+----+
                         |            |    |
                         |          (Yes) (No)
                         | <----------+    |
                         v                 |
                      +----+    +-----+    |
                      |DLQ |    |Retry| <--+
                      +----+    +-----+
```

1. **Success**: Jobs transition from `waiting` -> `active` -> `completed`. Completed jobs are automatically removed from Redis after 100 seconds to prevent resource leakage.
2. **Permanent Failures**: Failures identified as permanent (like invalid email addresses or bounces) bypass the retry logic and transition straight to `failed`, routing directly to the **Dead Letter Queue (`email-dlq`)**.
3. **Transient Failures**:
   * If the job has failed fewer than 5 times, it is placed in the **`email-retry`** queue in a `delayed` state.
   * The wait delay is calculated exponentially: `(1000ms * 2^attempts) + random_jitter`.
   * After 5 failed attempts, the job is routed to `email-dlq`.
4. **Provider Outage (Circuit Breaker)**:
   * If all mock email providers fail consecutively, the `EmailSenderService` throws an outage exception.
   * The worker catches this outage error, **pauses the source queue**, and sets a 15-second timer (`circuitBreakerConfig.CIRCUIT_OPEN_DURATION_MS`).
   * When the timer runs out, the queue is resumed, and workers pick up where they left off.

---

### D. Configuration Architecture (Global vs. Queue-Specific)

To maintain a clean separation of concerns, developer-facing settings are split:

1. **Queue-Specific Constraints (`src/constants/queue.ts`)**:
   Adjust worker concurrency and global rate-limiting throttling settings per queue.
2. **Global & Resilience Settings (`src/config/bullmq.ts`)**:
   Centralize Redis connection parameters, job lifecycle retention durations, and circuit breaker metrics (`MAX_FAILURES` and `CIRCUIT_OPEN_DURATION_MS`).

---

## 3. Redis Key Namespaces and Naming

There are two independent key namespaces in the current implementation. Seeing both `bull:*` and `idempotency:*` keys in Redis is expected.

### A. BullMQ-managed keys

BullMQ uses `bull` as its default key prefix. This project does not currently override the BullMQ `prefix` option in `src/config/bullmq.ts` or in its direct `Queue` and `Worker` constructors. A queue named `email-bulk` therefore has keys in the form:

```text
bull:email-bulk:<bullmq-key>
```

For example, the queue's waiting, active, completed, failed, delayed, metadata, and event data are represented by BullMQ-managed keys under that queue namespace. The exact suffixes are BullMQ implementation details and can vary by BullMQ version; applications should manage queue state through BullMQ APIs rather than modifying these keys directly.

The queue name is not the Redis prefix. `email-critical`, `email-normal`, `email-bulk`, `email-retry`, and `email-dlq` are queue names; `bull` is the prefix shared by those queues.

### B. Application-managed idempotency keys

`EmailProducer` creates its own Redis keys, independently of BullMQ:

```text
idempotency:email:<emailType-or-default>:<userId-or-recipient>
```

It creates these using `SET <key> 1 EX <ttl> NX`. `NX` ensures that only one concurrent producer acquires a given key; `EX` expires the lock after its configured TTL. `enqueueBulk()` pipelines these lock commands, then calls BullMQ `addBulk()` for the jobs whose locks were acquired.

The TTL comes from the enqueue option when provided, otherwise from `TTL_MAP` in `src/constants/queue.ts`. A custom idempotency prefix does not automatically change or configure BullMQ keys, and changing the BullMQ prefix does not automatically change these idempotency keys.

The load-test payload does not provide `userId`, so its idempotency identifier is the generated recipient address. The test also supplies a unique `jobId`; this is separate from the idempotency key. A job ID prevents duplicate BullMQ jobs in a queue, whereas the idempotency key is an application-level lock.

### C. Redis cache prefix is a third, separate setting

`REDIS_KEY_PREFIX` is used by the application's cache `RedisService`. It is not the BullMQ prefix and is not applied to the direct `ioredis` calls used for email idempotency. Do not assume changing `REDIS_KEY_PREFIX` will rename either BullMQ or email idempotency keys.

### D. Recommended naming convention

For multiple applications or environments sharing one Redis deployment, use an explicit application-and-environment namespace, for example:

```text
BullMQ prefix:       nest-prisma-template:prod:bull
Idempotency prefix:  nest-prisma-template:prod:idempotency:email
```

Use the corresponding `dev`, `test`, or staging namespace outside production. Keep queue names stable and descriptive (`email-bulk`, etc.), and keep environment names in the shared prefix so that deployments cannot accidentally consume or clear another environment's jobs. Avoid putting credentials or unnecessary personal data in key names. Where the recipient is used as the idempotency identifier, consider using a stable user ID or a one-way digest instead, provided that it preserves the intended deduplication semantics.

### E. How to customize the namespaces safely

1. Add an explicit BullMQ `prefix` to the shared BullMQ configuration in `src/config/bullmq.ts`. Use BullMQ's `prefix` option; do **not** set ioredis `keyPrefix` on the Redis connection used by BullMQ. BullMQ constructs and accesses its own related keys, and an ioredis-level rewrite can make those keys inconsistent.
2. Make every BullMQ object use the same prefix: the Nest `BullModule.forRoot()` configuration and each direct `new Queue()` / `new Worker()` in `src/modules/queue/core/worker.factory.ts` and `src/modules/queue/services/dlq-replay.service.ts`. Also cover dynamically created queues used for circuit-breaker pause/resume and DLQ replay. A mismatch can make producers, workers, and management services appear to use different queues.
3. Give application-managed idempotency keys a separate explicit prefix in `EmailProducer.enqueue()` and `EmailProducer.enqueueBulk()`. Update the `SCAN MATCH` pattern in `EmailProducer.clearAll()` to match that prefix; otherwise queue cleanup and lock cleanup will target different namespaces.
4. Verify the active namespace with Redis `SCAN` and Bull Board, and check TTLs on idempotency locks. Prefer `SCAN` over `KEYS` on a live Redis instance.
5. Plan a namespace change as a migration, not a rename. Existing Redis keys are not renamed when configuration changes. First stop or pause producers, then drain/process the old queues or deliberately keep workers on the old namespace until they are empty. Account for the longest outstanding idempotency TTL before switching producers if duplicate suppression must remain continuous. Only remove old keys after confirming they are no longer needed.

Do not delete BullMQ's internal keys individually or use `FLUSHDB` to clear queues. Use BullMQ queue operations and this application's queue-management endpoints instead. These operations affect jobs and locks, so only run destructive queue cleanup in the intended environment.

### F. Important load-test and cleanup caveats

- The current load-test batch size in `src/modules/system/system.controller.ts` is `10`. Any other batch-size figure in documentation should be treated as stale until reconciled with the code.
- The `clearAll()` method scans and deletes all keys matching its idempotency pattern, not only locks created by the current load-test run. A shared Redis database makes environment-specific namespaces especially important before invoking cleanup.
- A lock is acquired before the queue add occurs. If queue insertion fails after lock acquisition, the lock remains until its TTL expires; a retry using the same idempotency identity can therefore be skipped temporarily.
- Jobs, idempotency locks, and cache entries have different ownership and expiration rules. Inspect the appropriate namespace and use the owning service/API when diagnosing or cleaning up each type.

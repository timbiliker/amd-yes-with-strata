# Qwen4 prefill / decode benchmark — 2026-12-25

Setup at test time: Strata App 0.2.41 / engine 0.1.93 (q4_lite HIP), RX 7600 XT
main engine, 780M vision reader resident on UMA, 200K context, cuda host config
`--vram-reserve-mib 128`, `STRATA_ARENA_PIN_GIB=8`, hipBLASLt gfx1102 table on,
DFlash2 spec 8 / draft-conf 0.7.

Requests: 2 rounds each. Unique nonce at the start of every prompt so the engine
log shows `0 reused` (cold prefill). T2 = `whea-baseline-20261221.md`, max 700;
T4 = whea + hermes SOUL + hermes memories + GSQ-RCO install record, max 1000.
Temperature 0, non-streaming.

## Results

| Test | Round | Prompt tokens | Reused | Prefill | Decode | Generated |
|---|---|---:|---:|---:|---:|---:|
| T2 short | 1 | 7,396 | 0 | 1,044.4 tok/s | 62.7 tok/s | 700 |
| T2 short | 2 | 7,396 | 0 | 1,081.5 tok/s | 65.4 tok/s | 657 |
| T4 long | 1 | 24,569 | 0 | 1,416.9 tok/s | 54.6 tok/s | 1,000 |
| T4 long | 2 | 24,569 | 0 | 1,429.2 tok/s | 57.0 tok/s | 1,000 |

Average:

- T2: prefill **1,063 tok/s**, decode **64.1 tok/s**
- T4: prefill **1,423 tok/s**, decode **55.8 tok/s**

Wall time: T2 17.3–18.3 s; T4 34.7–35.7 s (includes generation of 700/1,000 tokens).

Engine log samples:

```
strata serve: prompt 7396 tokens = 0 reused + 7396 read in 6839 ms (1081.5 tok/s), 657 generated in 10048 ms (65.4 tok/s)
strata serve: prompt 24569 tokens = 0 reused + 24569 read in 17190 ms (1429.2 tok/s), 1000 generated in 17543 ms (57.0 tok/s)
```

For context, the earlier tuning record (`strata-tuning-20261222.md`) had the A0
baseline at T2 878.9 prefill / 66.2 decode and T4 1,109.4 / 58.8. The prefill
numbers are now higher; decode is slightly lower, with the current pin cap 8 and
resident 780M vision reader as notable differences from the earlier AA runs.

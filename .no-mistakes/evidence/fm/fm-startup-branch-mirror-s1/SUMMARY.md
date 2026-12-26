# Supervision-branch re-mirror replay cap: live probe on the real Pi SDK 1.10.0

The real main AgentSession and the real fm-branch-supervision + fm-primary-pi-watch extensions ran in-process. A local fake provider stood in for the network (fetch intercepted, nothing left the machine). The supervision branch's first provider request was captured.
Approximate tokens = request bytes / 4.

| run | main dialog | cursor | branch req msgs | branch req bytes | ~tokens | mirrored entries | notice |
|---|---|---|---|---|---|---|---|
| base c229a8a9 | 680 msgs / 752 KB | torn | 682 | 841,214 | ~210,304 | 680 | none |
| target 472fc212 | 680 msgs / 752 KB | torn | 31 | 79,234 | ~19,809 | 28 (31.2 KB) | (652 earlier mirrored entries are not shown) |
| target | 680 msgs / 752 KB | absent | 31 | 79,234 | ~19,809 | 28 | (652 earlier ... not shown) |
| target | 60 short msgs | torn | 43 | 49,321 | ~12,330 | 40 (msg cap) | (20 earlier ... not shown) |
| target | 6 short msgs | torn | 8 | 46,857 | ~11,714 | 6 | none (no false disclosure) |
| target | 10 + one 40 KB latest captain msg | torn | 4 | 86,577 | ~21,644 | 1 (latest kept whole) | (10 earlier ... not shown) |

The incident was 679 msgs / 747 KB, which produced a 192,709-token branch first turn against a normal floor of 12,185 tokens.

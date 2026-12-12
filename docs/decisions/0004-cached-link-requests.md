# ADR 0004 — Restore bounded download link requests for cached reads

The 1.2.2 WebDAV cache could reopen a file after the link API returned size
code 23018. One range request against an offline fixture produced twelve
identical link requests, including the first. A direct engine open produced
one. Build 2 of 2.0.1 restores the cached behavior with an explicit limit.
This supersedes the single-attempt rule of ADR 0003 for this case only.

Scope the budget to a read-only cached range open. Keep the requests inside
the provider so that waiting clients receive one result, the last attempt
can complete and no extra downloader outlives the read. Use the original
request, account, file ID, endpoint and client profile throughout. Honor the
existing pacer and cancellation. Count temporary gateway errors against
the same limit. Only a decoded size code can repeat a size response. A rate limit, authentication challenge, server backoff or another
error ends this sequence. Do not retry a denied content GET or task poll.

Normal links still need one request. A successful link ends the sequence
and passes through all range, ETag and cache checks from ADR 0002. If the
size response persists, surface the error without requesting any content.
A repeat cannot grant permission. Tests use synthetic data on loopback.

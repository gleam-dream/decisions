# Deny: an absolute policy answer

Status: ready-for-agent
Category: enhancement

AI-assisted contribution.

`policy.Outcome` gains `Deny(reason)`: its codec, `check`, `evaluate` and timeline. A first answer `Deny` rejects the occurrence by the policy on every point. On a bundle point a verdict that would leave a denied list is refused `PolicyDenies(reason)` and writes nothing; `record_refusal` keeps it. Tests: an ordinary point rejected at admission and on an answer; a bundle verdict refused.

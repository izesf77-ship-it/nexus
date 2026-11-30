# Crypto Dependency Audit (Stage 4)

Проверено: `cargo audit`, `cargo tree -i`, RustSec, crates.io.

## Остаются (blocker)
- RUSTSEC-2026-0620 curve25519-dalek 4.1.3 (AVX-512 scalar bug) — через ed25519-dalek 2.2.
- RUSTSEC-2026-0387 crypto-bigint 0.5.5 (timing) — через p256 0.13/hpke-rs 0.7.
- RUSTSEC-2026-0331/0330 libcrux-kem 0.0.9 — в lock, не в сборке.

Обновление невозможно: ed25519-dalek 2.2 требует curve25519-dalek ^4, p256 0.13 —
crypto-bigint ^0.5. OpenMLS 0.10.0-rc.1 переходит на ed25519-dalek 3/p256 0.14/hpke-rs 0.8,
но стабильного релиза нет; RC не объявляется production-ready.

## Вывод
OpenMLS 0.9.2 не годится для production. Нужен 0.10 stable (или аудированный патч).
`cargo audit` в CI оставлен non-blocking с артефактом отчёта.

# Changelog

## 2026-12-18

- 0.2.0: FK-SPEC 2.0 (FK/2) profile, opt-in via `Configuration.set_profile(:fk2)` or the per-key/ring/tag `:profile` option; FK/1 unchanged and still the default. Adds atomic Memory and Redis handlers (`set_nx`, `incr` with TTL, `set_multi`), version TTL policy with a public `ttl:` override on `FK2.increment/2` and `FK2.reset/2`, metadata sidecars, and the TCK conformance shim (`bin/fk-shim`, `scripts/tck.sh`).

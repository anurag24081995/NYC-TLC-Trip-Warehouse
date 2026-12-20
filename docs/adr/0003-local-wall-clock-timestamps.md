# ADR-0003: Store trip times as local wall-clock `timestamp` (without time zone)

* **Status:** Accepted
* **Date:** 2026-11-21

## Context

TLC publishes pickup and dropoff times as naive local times in New York. Every
consumer question is phrased in local time: "trips at 8 am", "the evening
peak", "Thanksgiving".

## Decision

Keep `timestamp without time zone`, holding local New York wall-clock time,
from staging through to the fact. Derive the date and time keys directly from
it. The session and server run in UTC, which doesn't affect naive timestamps.

## Consequences

* Day-part and calendar analysis is exact and needs no conversion.
* **DST caveat.** On the autumn fall-back night, local times from 01:00 to
  01:59 occur twice. A trip from 01:50 (EDT) to 01:10 (EST) looks like a
  negative duration and is quarantined as `NEGATIVE_DURATION`. That affects a
  handful of rows a year, and they stay visible in quarantine. On the spring
  forward night, durations that cross 02:00 come out an hour too long.
* If UTC is ever needed, derive it at query time with
  `pickup_ts AT TIME ZONE 'America/New_York'`. That is correct everywhere
  except the ambiguous hour.

## Alternatives considered

* **Convert to `timestamptz` on ingest.** The fall-back hour is ambiguous at
  source, so the conversion would have to guess. It would add complexity and a
  silent error where the current design has a visible one.
